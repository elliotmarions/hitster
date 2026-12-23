-- =====================================================================
--  LÅTSNURRAN – svarstiden räknas efter låten: 30 s, 1 min, obegränsat
--
--  0086 gjorde svarstiden till låtens speltid. Nu spelas låten alltid i
--  25 s, och svarstiden börjar när den tystnat. answer_seconds = 0 betyder
--  obegränsat. 45 s utgår; rum som står på det får 1 min.
--
--  När tiden är ute avslöjas rundan, och den som inte låst in står utan
--  svar. Värdens klient sköter det, men är värdens telefon låst skulle
--  rundan stå still. reveal_answers släpper därför in vilken spelare som
--  helst i rummet EFTER deadline. Före deadline är det fortfarande bara
--  värden, och vid obegränsad tid alltid.
--
--  25 sekunder MÅSTE spegla CLIP_SECONDS i src/lib/constants.js.
--
--  Fristående från 0086 och idempotent.
-- =====================================================================

alter table public.rooms
  add column if not exists answer_seconds smallint not null default 30;

alter table public.rooms drop constraint if exists rooms_answer_seconds_check;
update public.rooms set answer_seconds = 60 where answer_seconds not in (0, 30, 60);
alter table public.rooms
  add constraint rooms_answer_seconds_check check (answer_seconds in (0, 30, 60));

grant update (answer_seconds) on public.rooms to authenticated;

create or replace function public.reveal_answers(p_room_id uuid)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  v_uid   uuid := auth.uid();
  v_room  public.rooms;
  v_round public.rounds;
begin
  select * into v_room from public.rooms where id = p_room_id;
  if v_room.id is null then raise exception 'Rummet finns inte'; end if;

  -- Låser raden som lock_answer gör, så ett svar som låses in i samma
  -- ögonblick antingen hinner med och rättas, eller kommer för sent.
  select * into v_round from public.rounds
    where room_id = p_room_id order by round_number desc limit 1
    for update;

  if v_room.host_user_id is distinct from v_uid then
    if not exists (
      select 1 from public.players where room_id = p_room_id and user_id = v_uid
    ) then
      raise exception 'Du är inte med i rummet';
    end if;
    if v_room.answer_seconds = 0
       or v_round.category = 'sing'
       or v_round.current_track_id is null
       or v_round.timer_start_at is null
       or now() < v_round.timer_start_at + make_interval(secs => 25 + v_room.answer_seconds)
    then
      raise exception 'Bara värden kan avslöja svaren';
    end if;
  end if;

  if v_round.id is null then raise exception 'Ingen runda är igång'; end if;
  -- Redan avslöjad: flera klienter kan be om det samtidigt.
  if coalesce(v_round.answers_revealed, false) then return; end if;

  update public.rounds set answers_revealed = true where id = v_round.id;
  perform public._grade_round(v_round.id);
end;
$$;

revoke all on function public.reveal_answers(uuid) from public, anon;
grant execute on function public.reveal_answers(uuid) to authenticated;
