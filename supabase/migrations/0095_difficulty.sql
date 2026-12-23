-- =====================================================================
--  LÅTSNURRAN – Sjung vidare: Lätt eller Svår
--
--  Lätt drar bara kända låtar, Svår alla sjungbara (som hittills). Nya rum
--  börjar på Lätt: hellre för enkelt än för svårt. Bingon påverkas inte.
--
--  Hur känd en låt är står i track_pool.hit_score, 0–100 (0094,
--  scripts/build-hit-scores.py). Låtar jämförs bara med andra från samma
--  årtionde och språk. Ett gemensamt mått hade gjort Lätt till en ren
--  2010-talspott, eftersom nya låtar strömmas mest. Gränsen för Lätt
--  bestäms i _easy_min() och bara där.
--
--  Räcker de kända låtarna inte till (smalt urval, lång kväll) tas den
--  kändaste ospelade låten som är kvar. Det blir gradvis svårare i stället
--  för att samma låt kommer igen.
--
--  En första version av filen lade svårigheten även på bingon. Sista delen
--  återställer det, och är verkningslös där den versionen aldrig kördes.
--
--  KRÄVER 0094 (annars finns inga kända låtar att dra). Idempotent.
-- =====================================================================

alter table public.rooms
  add column if not exists difficulty text not null default 'easy';
alter table public.rooms drop constraint if exists rooms_difficulty_check;
alter table public.rooms
  add constraint rooms_difficulty_check check (difficulty in ('easy', 'hard'));

-- Lobbyns reglage skrivs direkt av värden; kolumnlistan i granten är skyddet.
grant update (difficulty) on public.rooms to authenticated;

-- ---------------------------------------------------------------- filtret
-- Gränsen för Lätt. Utan `set search_path`, så att planeraren kan veckla in
-- den: villkoret prövas på varje rad i potten, och som ett eget funktions-
-- anrop per rad tog en dragning över en sekund.
create or replace function public._easy_min()
returns smallint
language sql
immutable
as $$ select 60::smallint $$;
revoke all on function public._easy_min() from public, anon, authenticated;

-- _pool_bands (0078) som bara väljer bland årsspann med låtar i rätt svårighet.
create or replace function public._pool_bands(
  p_swedish boolean, p_bands jsonb, p_genres jsonb, p_difficulty text)
returns jsonb
language sql
volatile
set search_path = public
as $$
  select coalesce(
    (select jsonb_build_array(b)
       from jsonb_array_elements(coalesce(p_bands, '[]'::jsonb)) b
      where exists (
        select 1 from public.track_pool tp
         where (p_difficulty is distinct from 'easy' or tp.hit_score >= public._easy_min())
           and public._pool_match(tp, p_swedish, jsonb_build_array(b), p_genres))
      order by random()
      limit 1),
    public._pool_bands(p_swedish, p_bands, p_genres));
$$;
revoke all on function public._pool_bands(boolean, jsonb, jsonb, text) from public, anon, authenticated;

-- ---------------------------------------------------------------- Sjung vidare
-- Som 0092, plus svårigheten: kända låtar i valt spann, kända låtar i hela
-- urvalet, kändaste som är kvar, och sist en låt som redan spelats.
create or replace function public._sing_pick(p_room public.rooms)
returns public.track_pool
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_track public.track_pool;
  v_bands jsonb := public._pool_bands(p_room.swedish_mode, p_room.year_bands, p_room.genres, p_room.difficulty);
  v_try   int;
begin
  for v_try in 1..4 loop
    select tp.* into v_track from public.track_pool tp
     where (v_try > 2 or p_room.difficulty <> 'easy' or tp.hit_score >= public._easy_min())
       and public._pool_match(tp, p_room.swedish_mode,
                              case when v_try = 1 then v_bands else p_room.year_bands end,
                              p_room.genres)
       and public._sing_ok(tp)
       and (v_try = 4 or not exists (select 1 from public.round_tracks rt
                                      where rt.room_id = p_room.id and rt.pool_id = tp.id))
     order by case when v_try = 3 then tp.hit_score end desc nulls last, random()
     limit 1;
    exit when v_track.id is not null;
  end loop;
  if v_track.id is null then
    raise exception 'Inga sjungbara låtar i ert urval – bredda det i lobbyn';
  end if;
  return v_track;
end $$;
revoke all on function public._sing_pick(public.rooms) from public, anon, authenticated;

-- ---------------------------------------------------------------- räknaren
-- Ny parameter med standardvärde: en flik som inte laddats om anropar med de
-- tre gamla och får alla sjungbara låtar räknade, precis som förut.
drop function if exists public.track_pool_sing_count(boolean, jsonb, jsonb);
create or replace function public.track_pool_sing_count(
  p_swedish boolean default null, p_bands jsonb default '[]'::jsonb,
  p_genres jsonb default '[]'::jsonb, p_difficulty text default 'hard')
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_antal bigint;
begin
  perform public._rate_limit('pool_selection_count', 60, interval '1 minute');
  select count(*) into v_antal from public.track_pool tp
   where (p_difficulty is distinct from 'easy' or tp.hit_score >= public._easy_min())
     and public._pool_match(tp, p_swedish, p_bands, p_genres)
     and public._sing_ok(tp);
  return v_antal;
end $$;
revoke all on function public.track_pool_sing_count(boolean, jsonb, jsonb, text) from public, anon;
grant execute on function public.track_pool_sing_count(boolean, jsonb, jsonb, text) to authenticated;

-- ---------------------------------------------------------------- bingon
-- Återställning. Räknaren är den från 0058, och start_random_track och
-- poll_track_start är ordagrant de från 0089.
drop function if exists public.track_pool_selection_count(boolean, jsonb, jsonb, text);
create or replace function public.track_pool_selection_count(
  p_swedish boolean default null,
  p_bands   jsonb   default '[]'::jsonb,
  p_genres  jsonb   default '[]'::jsonb)
returns bigint
language plpgsql security definer set search_path = public
as $function$
declare
  v_antal bigint;
begin
  perform public._rate_limit('pool_selection_count', 60, interval '1 minute');
  select count(*) into v_antal from public.track_pool tp
   where public._pool_match(tp, p_swedish, p_bands, p_genres);
  return v_antal;
end;
$function$;
revoke all on function public.track_pool_selection_count(boolean, jsonb, jsonb) from public, anon;
grant execute on function public.track_pool_selection_count(boolean, jsonb, jsonb) to authenticated;

CREATE OR REPLACE FUNCTION public.start_random_track(p_room_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_uid   uuid := auth.uid();
  v_room  public.rooms;
  v_round public.rounds;
  v_track public.track_pool;
  v_bands jsonb;
  v_req   bigint;
begin
  perform public._rate_limit('track_start', 20, interval '1 minute');
  select * into v_room from public.rooms where id = p_room_id;
  if v_room.id is null then raise exception 'Rummet finns inte'; end if;
  if v_room.host_user_id <> v_uid then raise exception 'Bara värden kan starta låten'; end if;

  select * into v_round from public.rounds
    where room_id = p_room_id order by round_number desc limit 1;
  if v_round.id is null then raise exception 'Snurra först – ingen runda att spela'; end if;
  if v_round.current_track_id is not null then raise exception 'Rundan har redan en låt'; end if;

  delete from public.pending_tracks where room_id = p_room_id;

  -- Samma band gäller alla tre stegen: faller steg 1 ska steg 2 leta i det
  -- urval rundan redan bestämt sig för, inte i ett annat.
  v_bands := public._pool_bands(v_room.swedish_mode, v_room.year_bands, v_room.genres);

  -- Steg 1: ospelad i rummet OCH inte känd som ohittbar.
  select tp.* into v_track from public.track_pool tp
    where public._pool_match(tp, v_room.swedish_mode, v_bands, v_room.genres)
        and (v_round.category is distinct from 'genre'
             or public._genre_key(tp.genre) is not null)
        and (v_round.category is distinct from 'solo_group'
             or tp.artist_type is not null)
        and (v_round.category is distinct from 'sing'
             or public._sing_ok(tp))
      and not exists (select 1 from public.round_tracks rt
                      where rt.room_id = p_room_id and rt.pool_id = tp.id)
      and (tp.preview_url is not null
           or tp.preview_checked_at is null
           or tp.preview_checked_at < now() - interval '7 days')
    order by random() limit 1;

  -- Steg 2: släpp kravet på ospelad, behåll bortsorteringen av ohittbara.
  if v_track.id is null then
    select tp.* into v_track from public.track_pool tp
      where public._pool_match(tp, v_room.swedish_mode, v_bands, v_room.genres)
        and (v_round.category is distinct from 'genre'
             or public._genre_key(tp.genre) is not null)
        and (v_round.category is distinct from 'solo_group'
             or tp.artist_type is not null)
        and (v_round.category is distinct from 'sing'
             or public._sing_ok(tp))
        and (tp.preview_url is not null
             or tp.preview_checked_at is null
             or tp.preview_checked_at < now() - interval '7 days')
      order by random() limit 1;
  end if;

  -- Steg 3: smal pott där allt är markerat – hellre en osäker låt än inget.
  if v_track.id is null then
    select tp.* into v_track from public.track_pool tp
      where public._pool_match(tp, v_room.swedish_mode, v_bands, v_room.genres)
        and (v_round.category is distinct from 'genre'
             or public._genre_key(tp.genre) is not null)
        and (v_round.category is distinct from 'solo_group'
             or tp.artist_type is not null)
        and (v_round.category is distinct from 'sing'
             or public._sing_ok(tp))
      order by random() limit 1;
  end if;
  if v_track.id is null then raise exception 'Låtpotten är tom'; end if;

  -- Cacheträff: starta direkt, utan att fråga iTunes. Katalograder har ingen
  -- hållbarhetsgräns – de är inte hittade via sökningen och kan inte
  -- verifieras om den vägen.
  if v_track.preview_url is not null
     and (v_track.preview_source = 'catalog'
          or v_track.preview_checked_at > now() - interval '30 days') then
    update public.rounds
      set current_track_id = v_track.preview_url,
          state = 'playing',
          timer_start_at = now() + interval '3 seconds'
      where id = v_round.id;

    insert into public.round_tracks (round_id, room_id, pool_id, meta)
    values (v_round.id, p_room_id, v_track.id,
            jsonb_build_object('name', v_track.title, 'artist', v_track.artist,
                               'year', v_track.year::text,
                               'genre', public._genre_key(v_track.genre),
                               'artist_type', v_track.artist_type,
                               'sv', v_track.sv))
    on conflict (round_id) do update
      set meta = excluded.meta, pool_id = excluded.pool_id;
    return;
  end if;

  v_req := net.http_get(
    url := public._itunes_search_url(public._clean_title(v_track.title) || ' ' || v_track.artist),
    timeout_milliseconds := 4000
  );

  insert into public.pending_tracks (room_id, round_id, request_id, pool_id, attempts_left, search_stage)
  values (p_room_id, v_round.id, v_req, v_track.id, 4, 1);

  -- Säg till ALLA att en låt är på väg. Utan det här visste bara värden
  -- (som tryckte på knappen) att något hände, och övriga satt i tystnad.
  update public.rounds set state = 'loading' where id = v_round.id;
end $function$
;

CREATE OR REPLACE FUNCTION public.poll_track_start(p_room_id uuid)
 RETURNS rounds
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_uid   uuid := auth.uid();
  v_room  public.rooms;
  v_round public.rounds;
  v_p     public.pending_tracks;
  v_status int;
  v_timed  boolean;
  v_body   text;
  v_track  public.track_pool;
  v_bands  jsonb;
  v_url    text;
  v_req    bigint;
  v_bad_net boolean;
begin
  perform public._rate_limit('track_poll', 200, interval '1 minute');
  select * into v_room from public.rooms where id = p_room_id;
  if v_room.id is null then raise exception 'Rummet finns inte'; end if;
  -- Medlemskap räcker (0077). Förut krävdes värd, vilket band hela
  -- tillståndsmaskinen till en enda flik: backgroundade värden den strypte
  -- mobilen timers och rundan stod still för alla andra.
  if not exists (
    select 1 from public.players p where p.room_id = p_room_id and p.user_id = v_uid
  ) then
    raise exception 'Du är inte med i rummet';
  end if;

  select * into v_round from public.rounds
    where room_id = p_room_id order by round_number desc limit 1;

  -- for update: två pollare får inte skicka var sin sökning för samma rad.
  select * into v_p from public.pending_tracks where room_id = p_room_id for update;
  if v_p.room_id is null then
    if v_round.id is not null and v_round.current_track_id is not null then
      return v_round;
    end if;
    raise exception 'Ingen pågående låtstart';
  end if;

  if v_round.id is null or v_p.round_id <> v_round.id or v_round.current_track_id is not null then
    delete from public.pending_tracks where room_id = p_room_id;
    if v_round.id is not null and v_round.current_track_id is not null then
      return v_round;
    end if;
    raise exception 'Ingen pågående låtstart';
  end if;

  select status_code, timed_out, content into v_status, v_timed, v_body
    from net._http_response where id = v_p.request_id;
  if not found then
    return null;
  end if;

  select * into v_track from public.track_pool where id = v_p.pool_id;

  v_bad_net := coalesce(v_status, 0) <> 200 or coalesce(v_timed, false);
  v_url := null;
  if not v_bad_net then
    v_url := public._itunes_pick(v_body, v_track.title, v_track.artist);
  end if;

  if v_url is not null then
    update public.rounds
      set current_track_id = v_url,
          state = 'playing',
          timer_start_at = now() + interval '3 seconds'
      where id = v_round.id
      returning * into v_round;

    insert into public.round_tracks (round_id, room_id, pool_id, meta)
    values (v_round.id, p_room_id, v_track.id,
            jsonb_build_object('name', v_track.title, 'artist', v_track.artist,
                               'year', v_track.year::text,
                               'genre', public._genre_key(v_track.genre),
                               'artist_type', v_track.artist_type,
                               'sv', v_track.sv))
    on conflict (round_id) do update
      set meta = excluded.meta, pool_id = excluded.pool_id;

    update public.track_pool
      set preview_url = v_url, preview_checked_at = now()
      where id = v_track.id;

    delete from public.pending_tracks where room_id = p_room_id;
    return v_round;
  end if;

  if v_bad_net then
    if v_p.net_retries >= 1 then
      delete from public.pending_tracks where room_id = p_room_id;
      raise exception 'Kunde inte nå musiktjänsten just nu (%) – vänta en stund och försök igen.',
        case when coalesce(v_timed, false) then 'timeout' else 'svar ' || coalesce(v_status, 0)::text end;
    end if;
    v_req := net.http_get(
      url := case when v_p.search_stage = 1
                  then public._itunes_search_url(public._clean_title(v_track.title) || ' ' || v_track.artist)
                  else public._itunes_search_url(v_track.title || ' ' || v_track.artist) end,
      timeout_milliseconds := 4000
    );
    update public.pending_tracks
      set request_id = v_req, net_retries = v_p.net_retries + 1 where room_id = p_room_id;
    return null;
  end if;

  if v_p.search_stage = 1 then
    v_req := net.http_get(
      url := public._itunes_search_url(v_track.title || ' ' || v_track.artist),
      timeout_milliseconds := 4000
    );
    update public.pending_tracks
      set request_id = v_req, search_stage = 2, net_retries = 0 where room_id = p_room_id;
    return null;
  end if;

  -- Katalograder får ALDRIG nollställas här: de hittades inte via sökningen
  -- och kan inte verifieras den vägen, så en miss betyder ingenting om dem.
  -- _mark_unfindable() bär spärren (0071) – tidigare skrevs raden rakt av.
  perform public._mark_unfindable(v_p.pool_id);

  if v_p.attempts_left <= 1 then
    delete from public.pending_tracks where room_id = p_room_id;
    raise exception 'Hittade ingen spelbar låt just nu – försök igen.';
  end if;

  -- Ersättaren hämtas på samma villkor som den första låten. Ett nytt anrop,
  -- inte det gamla värdet: den låt som föll bort kan ha varit den sista
  -- spelbara i sitt band, och då ska ersättaren komma från ett band som
  -- fortfarande har något att ge.
  v_bands := public._pool_bands(v_room.swedish_mode, v_room.year_bands, v_room.genres);

  select tp.* into v_track from public.track_pool tp
    where public._pool_match(tp, v_room.swedish_mode, v_bands, v_room.genres)
        and (v_round.category is distinct from 'genre'
             or public._genre_key(tp.genre) is not null)
        and (v_round.category is distinct from 'solo_group'
             or tp.artist_type is not null)
        and (v_round.category is distinct from 'sing'
             or public._sing_ok(tp))
      and tp.id <> v_p.pool_id
      and not exists (select 1 from public.round_tracks rt
                      where rt.room_id = p_room_id and rt.pool_id = tp.id)
      and (tp.preview_url is not null
           or tp.preview_checked_at is null
           or tp.preview_checked_at < now() - interval '7 days')
    order by random() limit 1;
  if v_track.id is null then
    delete from public.pending_tracks where room_id = p_room_id;
    raise exception 'Hittade ingen spelbar låt just nu – försök igen.';
  end if;

  -- Samma undantag som start_random_track fick i 0071: katalograder har ingen
  -- hållbarhetsgräns. Utan det skickades de till sökningen efter 30 dagar.
  if v_track.preview_url is not null
     and (v_track.preview_source = 'catalog'
          or v_track.preview_checked_at > now() - interval '30 days') then
    update public.rounds
      set current_track_id = v_track.preview_url,
          state = 'playing',
          timer_start_at = now() + interval '3 seconds'
      where id = v_round.id
      returning * into v_round;

    insert into public.round_tracks (round_id, room_id, pool_id, meta)
    values (v_round.id, p_room_id, v_track.id,
            jsonb_build_object('name', v_track.title, 'artist', v_track.artist,
                               'year', v_track.year::text,
                               'genre', public._genre_key(v_track.genre),
                               'artist_type', v_track.artist_type,
                               'sv', v_track.sv))
    on conflict (round_id) do update
      set meta = excluded.meta, pool_id = excluded.pool_id;

    delete from public.pending_tracks where room_id = p_room_id;
    return v_round;
  end if;

  v_req := net.http_get(
    url := public._itunes_search_url(public._clean_title(v_track.title) || ' ' || v_track.artist),
    timeout_milliseconds := 4000
  );
  update public.pending_tracks
    set request_id = v_req, pool_id = v_track.id,
        attempts_left = v_p.attempts_left - 1, search_stage = 1, net_retries = 0
    where room_id = p_room_id;
  return null;
end $function$
;

-- Sist: funktionerna ovan får inte längre använda den.
drop function if exists public._draw_track(public.rooms, text, bigint);

notify pgrst, 'reload schema';
