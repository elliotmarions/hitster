-- =====================================================================
--  LÅTSNURRAN – Sjung vidare: text efter stoppet, rättvist slut, byt låt
--
--  1. Bara låtar där det SJUNGS TEXT direkt efter stoppet får dras. Vilka
--     det är, och var i klippet låten ska tystna, ligger i track_pool.sing_url
--     och sing_cuts (0091), framräknat av scripts/analyze-vocals.py. Stoppet
--     slumpas alltså inte längre fritt mellan 9 och 15 sekunder, utan väljs
--     bland de analyserade punkterna. En låt utan analys spelas aldrig.
--
--  2. Rättvist slut. En omgång (rounds.sing_lap) är en tur per lag. När ett
--     lag nått målet får de som inte sjungit klart omgången sin tur, om de
--     fortfarande kan komma ikapp. Lika i topp ger en ny omgång mellan just
--     de lagen, tills ett lag leder ensamt.
--
--  3. sing_skip: värden byter låt. Turen markeras sing_skipped och SAMMA lag
--     får en ny låt. Överhoppade turer räknas varken som tur eller poäng.
--
--  4. sing_replay: värden spelar början eller facit igen, synkat hos alla.
--
--  5. Sjung vidare börjar med två lag, och spelarna fördelas jämnt.
--
--  KRÄVER 0091 (annars finns inga låtar att dra). Idempotent.
-- =====================================================================

-- ---------------------------------------------------------------- rounds
alter table public.rounds
  add column if not exists sing_lap int,
  add column if not exists sing_skipped boolean not null default false,
  add column if not exists sing_replay_part text,
  add column if not exists sing_replay_at timestamptz;
alter table public.rounds drop constraint if exists rounds_sing_replay_part_check;
alter table public.rounds
  add constraint rounds_sing_replay_part_check check (sing_replay_part in ('start', 'facit'));

-- ---------------------------------------------------------------- låtvalet
-- Känd nog (0089) OCH med minst en stoppunkt som följs av sjungen text.
create or replace function public._sing_ok(p_track public.track_pool)
returns boolean
language sql
immutable
set search_path = public
as $$
  select coalesce(p_track.deezer_rank, 0) >= case when p_track.sv then 60000 else 450000 end
     and p_track.sing_url is not null
     and coalesce(cardinality(p_track.sing_cuts), 0) > 0
$$;

-- En låt för turen: ospelad i rummet i första hand. Bandet (0078) väger
-- årsspannen lika, men är det valda bandet tomt på sjungbara låtar används
-- hela urvalet hellre än att turen faller.
create or replace function public._sing_pick(p_room public.rooms)
returns public.track_pool
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_track public.track_pool;
  v_bands jsonb := public._pool_bands(p_room.swedish_mode, p_room.year_bands, p_room.genres);
  v_try   int;
begin
  for v_try in 1..3 loop
    select tp.* into v_track from public.track_pool tp
     where public._pool_match(tp, p_room.swedish_mode,
                              case when v_try = 1 then v_bands else p_room.year_bands end,
                              p_room.genres)
       and public._sing_ok(tp)
       and (v_try = 3 or not exists (select 1 from public.round_tracks rt
                                      where rt.room_id = p_room.id and rt.pool_id = tp.id))
     order by random() limit 1;
    exit when v_track.id is not null;
  end loop;
  if v_track.id is null then
    raise exception 'Inga sjungbara låtar i ert urval – bredda det i lobbyn';
  end if;
  return v_track;
end $$;
revoke all on function public._sing_pick(public.rooms) from public, anon, authenticated;

-- ---------------------------------------------------------------- poängen
create or replace function public._sing_score(p_room_id uuid, p_team_id uuid)
returns int
language sql
stable
security definer
set search_path = public
as $$
  select count(*)::int from public.rounds
   where room_id = p_room_id and sing_team_id = p_team_id
     and sing_verdict and not sing_skipped;
$$;
revoke all on function public._sing_score(uuid, uuid) from public, anon, authenticated;

-- Lagen som inte sjungit än i en omgång, i turordning. Står flera lag lika
-- i topp på eller över målet när omgången börjar är det bara de som är med.
create or replace function public._sing_waiting(p_room_id uuid, p_lap int, p_target int)
returns uuid[]
language sql
stable
security definer
set search_path = public
as $$
  with lag as (
    select u.id, u.ord,
           -- Ställningen när omgången BÖRJADE: annars skulle ett lag kunna
           -- åka ur sin egen utslagsomgång för att motståndaren sjöng rätt.
           (select count(*) from public.rounds r
             where r.room_id = p_room_id and r.sing_team_id = u.id
               and r.sing_verdict and not r.sing_skipped
               and coalesce(r.sing_lap, 0) < p_lap) as s
      from unnest(public._sing_teams(p_room_id)) with ordinality u(id, ord)
  ), topp as (select max(s) as s from lag)
  select coalesce(array_agg(l.id order by l.ord), '{}')
    from lag l, topp
   where (topp.s < p_target or l.s = topp.s)
     and not exists (select 1 from public.rounds r
                      where r.room_id = p_room_id and r.sing_team_id = l.id
                        and coalesce(r.sing_lap, 0) = p_lap and not r.sing_skipped);
$$;
revoke all on function public._sing_waiting(uuid, int, int) from public, anon, authenticated;

-- Vinnaren, eller null om matchen ska fortsätta. Ett lag vinner när det
-- ensamt leder på minst målet och ingen som har sin tur kvar i omgången kan
-- komma ikapp (en tur ger högst ett poäng).
create or replace function public._sing_winner(p_room_id uuid, p_lap int, p_target int)
returns uuid
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_top     int;
  v_leaders uuid[];
begin
  select max(s) into v_top
    from (select public._sing_score(p_room_id, t) s from unnest(public._sing_teams(p_room_id)) t) x;
  if v_top is null or v_top < p_target then return null; end if;

  select array_agg(t) into v_leaders from unnest(public._sing_teams(p_room_id)) t
   where public._sing_score(p_room_id, t) = v_top;
  if cardinality(v_leaders) > 1 then return null; end if;

  if exists (
    select 1 from unnest(public._sing_waiting(p_room_id, p_lap, p_target)) t
     where t <> v_leaders[1] and public._sing_score(p_room_id, t) + 1 >= v_top
  ) then
    return null;
  end if;
  return v_leaders[1];
end $$;
revoke all on function public._sing_winner(uuid, int, int) from public, anon, authenticated;

create or replace function public._sing_finish(p_room_id uuid, p_team_id uuid, p_round_id uuid)
returns void
language sql
security definer
set search_path = public
as $$
  update public.rooms
    set status = 'finished',
        winner_team_id = p_team_id,
        winner_unit_ids = jsonb_build_array(p_team_id::text),
        winner_round_id = p_round_id
    where id = p_room_id;
$$;
revoke all on function public._sing_finish(uuid, uuid, uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------- RPC:er

-- Skapar turen och startar låten. Bara via sing_next_turn och sing_skip, som
-- har låst rummet och kontrollerat att det är värden.
create or replace function public._sing_start_turn(p_room public.rooms, p_team_id uuid, p_lap int)
returns public.rounds
language plpgsql
security definer
set search_path = public
as $$
declare
  v_track public.track_pool := public._sing_pick(p_room);
  v_round public.rounds;
begin
  insert into public.rounds (room_id, round_number, category, spun_by, state, sing_team_id,
                             sing_lap, sing_cut_at, current_track_id, timer_start_at)
  values (p_room.id,
          (select coalesce(max(round_number), 0) + 1 from public.rounds where room_id = p_room.id),
          'sing', p_room.host_user_id, 'playing', p_team_id, p_lap,
          v_track.sing_cuts[1 + floor(random() * cardinality(v_track.sing_cuts))::int],
          v_track.sing_url, now() + interval '3 seconds')
  returning * into v_round;

  insert into public.round_tracks (round_id, room_id, pool_id, meta)
  values (v_round.id, p_room.id, v_track.id,
          jsonb_build_object('name', v_track.title, 'artist', v_track.artist,
                             'year', v_track.year::text,
                             'genre', public._genre_key(v_track.genre),
                             'artist_type', v_track.artist_type,
                             'sv', v_track.sv));
  return v_round;
end $$;
revoke all on function public._sing_start_turn(public.rooms, uuid, int) from public, anon, authenticated;

create or replace function public.sing_next_turn(p_room_id uuid)
returns public.rounds
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid     uuid := auth.uid();
  v_room    public.rooms;
  v_prev    public.rounds;
  v_waiting uuid[];
  v_winner  uuid;
  v_lap     int := 1;
begin
  perform public._rate_limit('spin', 30, interval '1 minute');
  -- for update: två snabba klick får inte skapa två turer.
  select * into v_room from public.rooms where id = p_room_id for update;
  if v_room.id is null then raise exception 'Rummet finns inte'; end if;
  if v_room.host_user_id is distinct from v_uid then raise exception 'Bara värden kan dra nästa låt'; end if;
  if v_room.game_mode <> 'sing' then raise exception 'Rummet spelar inte Sjung vidare'; end if;
  if v_room.status <> 'playing' then raise exception 'Spelet är inte igång'; end if;

  if coalesce(cardinality(public._sing_teams(p_room_id)), 0) < 2 then
    raise exception 'Sjung vidare kräver minst två lag med spelare';
  end if;

  select * into v_prev from public.rounds
    where room_id = p_room_id order by round_number desc limit 1;

  if v_prev.id is not null then
    -- En tur som aldrig fick någon låt (rum från före 0092) räknas inte.
    if v_prev.current_track_id is null then
      update public.rounds set sing_skipped = true where id = v_prev.id;
      delete from public.pending_tracks where room_id = p_room_id;
    elsif v_prev.sing_verdict is null and not v_prev.sing_skipped then
      raise exception 'Döm förra låten innan ni drar nästa';
    end if;
    v_lap := coalesce(v_prev.sing_lap, 0);

    -- Ett lag kan ha lämnat sedan domen, och då kan matchen redan vara klar.
    v_winner := public._sing_winner(p_room_id, v_lap, v_room.sing_target);
    if v_winner is not null then
      perform public._sing_finish(p_room_id, v_winner, v_prev.id);
      return v_prev;
    end if;
  end if;

  v_waiting := public._sing_waiting(p_room_id, v_lap, v_room.sing_target);
  if cardinality(v_waiting) = 0 then
    v_lap := v_lap + 1;
    v_waiting := public._sing_waiting(p_room_id, v_lap, v_room.sing_target);
  end if;
  return public._sing_start_turn(v_room, v_waiting[1], v_lap);
end $$;

-- Byt låt: samma lag, samma omgång, ny låt. p_round_id är turen värden såg
-- när knappen trycktes – ett dubbelklick får inte byta bort även den nya.
create or replace function public.sing_skip(p_room_id uuid, p_round_id uuid)
returns public.rounds
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid   uuid := auth.uid();
  v_room  public.rooms;
  v_round public.rounds;
begin
  perform public._rate_limit('spin', 30, interval '1 minute');
  select * into v_room from public.rooms where id = p_room_id for update;
  if v_room.id is null then raise exception 'Rummet finns inte'; end if;
  if v_room.host_user_id is distinct from v_uid then raise exception 'Bara värden kan byta låt'; end if;
  if v_room.game_mode <> 'sing' then raise exception 'Rummet spelar inte Sjung vidare'; end if;
  if v_room.status <> 'playing' then raise exception 'Spelet är inte igång'; end if;

  select * into v_round from public.rounds
    where room_id = p_room_id order by round_number desc limit 1;
  if v_round.id is null or v_round.category <> 'sing' then raise exception 'Ingen tur är igång'; end if;
  if v_round.id <> p_round_id then return v_round; end if;
  if v_round.sing_verdict is not null then raise exception 'Låten är redan dömd'; end if;

  update public.rounds set sing_skipped = true where id = v_round.id;
  return public._sing_start_turn(v_room, v_round.sing_team_id, coalesce(v_round.sing_lap, 0));
end $$;

-- Spela början eller facit igen. Startar 1,5 s fram, precis som facit, så att
-- alla enheter hinner få händelsen.
create or replace function public.sing_replay(p_room_id uuid, p_part text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid   uuid := auth.uid();
  v_room  public.rooms;
  v_round public.rounds;
begin
  perform public._rate_limit('answer_reveal', 30, interval '1 minute');
  if p_part is null or p_part not in ('start', 'facit') then raise exception 'Okänd del av låten'; end if;
  select * into v_room from public.rooms where id = p_room_id;
  if v_room.id is null then raise exception 'Rummet finns inte'; end if;
  if v_room.host_user_id is distinct from v_uid then raise exception 'Bara värden kan spela igen'; end if;

  select * into v_round from public.rounds
    where room_id = p_room_id order by round_number desc limit 1 for update;
  if v_round.id is null or v_round.category <> 'sing' then raise exception 'Ingen tur är igång'; end if;
  if v_round.current_track_id is null
     or now() < v_round.timer_start_at + make_interval(secs => v_round.sing_cut_at::double precision) then
    raise exception 'Vänta tills låten tystnat';
  end if;
  if p_part = 'facit' and not v_round.answers_revealed then
    raise exception 'Spela facit först';
  end if;

  update public.rounds
    set sing_replay_part = p_part, sing_replay_at = now() + interval '1.5 seconds'
    where id = v_round.id;
end $$;

-- Domen, som i 0087. Skillnaden är slutet: matchen avgörs av _sing_winner.
create or replace function public.sing_judge(p_room_id uuid, p_correct boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid    uuid := auth.uid();
  v_room   public.rooms;
  v_round  public.rounds;
  v_me     public.players;
  v_winner uuid;
begin
  perform public._rate_limit('answer_override', 60, interval '1 minute');
  if p_correct is null then raise exception 'Välj rätt eller fel'; end if;
  -- Låsordning som överallt annars: rooms före rounds.
  select * into v_room from public.rooms where id = p_room_id for update;
  if v_room.id is null then raise exception 'Rummet finns inte'; end if;
  if v_room.game_mode <> 'sing' then raise exception 'Rummet spelar inte Sjung vidare'; end if;
  if v_room.status = 'finished' then raise exception 'Matchen är redan avgjord'; end if;

  select * into v_me from public.players where room_id = p_room_id and user_id = v_uid;
  if v_me.id is null then raise exception 'Du är inte med i rummet'; end if;

  select * into v_round from public.rounds
    where room_id = p_room_id order by round_number desc limit 1 for update;
  if v_round.id is null or v_round.category <> 'sing' then raise exception 'Ingen tur är igång'; end if;
  if not v_round.answers_revealed then raise exception 'Spela facit innan ni dömer'; end if;

  if v_room.host_user_id is distinct from v_uid and v_me.team_id is not distinct from v_round.sing_team_id then
    raise exception 'Ert eget lag sjöng – låt de andra döma';
  end if;

  update public.rounds set sing_verdict = p_correct where id = v_round.id;

  v_winner := public._sing_winner(p_room_id, coalesce(v_round.sing_lap, 0), v_room.sing_target);
  if v_winner is not null then
    perform public._sing_finish(p_room_id, v_winner, v_round.id);
  end if;
end $$;

revoke all on function public.sing_next_turn(uuid) from public, anon;
revoke all on function public.sing_skip(uuid, uuid) from public, anon;
revoke all on function public.sing_replay(uuid, text) from public, anon;
revoke all on function public.sing_judge(uuid, boolean) from public, anon;
grant execute on function public.sing_next_turn(uuid) to authenticated;
grant execute on function public.sing_skip(uuid, uuid) to authenticated;
grant execute on function public.sing_replay(uuid, text) to authenticated;
grant execute on function public.sing_judge(uuid, boolean) to authenticated;

-- ---------------------------------------------------------------- två lag
-- Minsta laget, det äldsta vid lika.
create or replace function public._sing_smallest_team(p_room_id uuid)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select t.id from public.teams t
   where t.room_id = p_room_id
   order by (select count(*) from public.players p where p.team_id = t.id), t.sort, t.created_at, t.id
   limit 1;
$$;
revoke all on function public._sing_smallest_team(uuid) from public, anon, authenticated;

-- Väljer värden Sjung vidare fylls lagen på till två och spelare utan lag
-- fördelas. Lag och placeringar som redan finns rörs inte. Färgerna är de
-- två första i TEAM_COLORS (src/lib/constants.js).
create or replace function public._sing_mode_teams()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_colors text[] := array['#22e6e6', '#ff4d9d'];
  v_n      int;
  v_player uuid;
begin
  select count(*) into v_n from public.teams where room_id = new.id;
  while v_n < 2 loop
    v_n := v_n + 1;
    insert into public.teams (room_id, name, color, sort)
    values (new.id, 'Lag ' || v_n, v_colors[v_n],
            (select coalesce(max(sort), 0) + 1 from public.teams where room_id = new.id));
  end loop;
  for v_player in
    select id from public.players where room_id = new.id and team_id is null order by joined_at, id
  loop
    update public.players set team_id = public._sing_smallest_team(new.id) where id = v_player;
  end loop;
  return null;
end $$;
revoke all on function public._sing_mode_teams() from public, anon, authenticated;

drop trigger if exists rooms_sing_mode_teams on public.rooms;
create trigger rooms_sing_mode_teams
  after update of game_mode on public.rooms
  for each row
  when (new.game_mode = 'sing' and old.game_mode is distinct from new.game_mode)
  execute function public._sing_mode_teams();

-- Den som går med senare hamnar i det minsta laget. Värden kan flytta fritt.
create or replace function public._sing_join_team()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.team_id is null
     and exists (select 1 from public.rooms where id = new.room_id and game_mode = 'sing') then
    new.team_id := public._sing_smallest_team(new.room_id);
  end if;
  return new;
end $$;
revoke all on function public._sing_join_team() from public, anon, authenticated;

drop trigger if exists players_sing_join_team on public.players;
create trigger players_sing_join_team
  before insert on public.players
  for each row execute function public._sing_join_team();

notify pgrst, 'reload schema';
