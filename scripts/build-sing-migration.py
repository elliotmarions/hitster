#!/usr/bin/env python3
"""Gör migrationen med stoppunkterna av ut-filen från analyze-vocals.py.

  python scripts/build-sing-migration.py ut.jsonl > supabase/migrations/0091_sing_cuts.sql
"""
import json
import sys

LIKHET = 64  # samma gräns som i analyze-vocals.py
PREFIX = "https://audio-ssl.itunes.apple.com/itunes-assets/"
HUVUD = """-- =====================================================================
--  LÅTSNURRAN – var låten tystnar i Sjung vidare
--
--  GENERERAD av scripts/build-sing-migration.py – ändra inte för hand.
--
--  sing_url   klippet som analyserats. Sjung vidare spelar just det här, inte
--             preview_url: den kan bytas mot ett annat utsnitt av låten när
--             uppslaget förnyas, och då stämmer inte stoppunkterna.
--  sing_cuts  sekunder in i klippet där låten får tystna. Efter varje punkt
--             sjungs det text (scripts/analyze-vocals.py: sången separerad
--             från musiken, taltolkad och jämförd med låtens riktiga text).
--
--  Ofarlig ensam: inget läser kolumnerna förrän 0092. Idempotent.
-- =====================================================================

alter table public.track_pool
  add column if not exists sing_url text,
  add column if not exists sing_cuts numeric(4, 1)[];

create temp table _sing_in (title text, artist text, sv boolean, url text, cuts numeric(4, 1)[]) on commit drop;
"""
FOT = f"""
update public.track_pool set sing_url = null, sing_cuts = null where sing_url is not null;

-- Samma nyckel som pottens unika index, så en rad träffar högst en låt.
update public.track_pool tp
   set sing_url = '{PREFIX}' || i.url, sing_cuts = i.cuts
  from _sing_in i
 where public._track_dedup_key(tp.title, tp.artist) = public._track_dedup_key(i.title, i.artist)
   and tp.sv = i.sv;

do $$
declare v_in int; v_ut int;
begin
  select count(*) into v_in from _sing_in;
  select count(*) into v_ut from public.track_pool where sing_url is not null;
  raise notice 'Stoppunkter: % låtar in, % träffade i potten', v_in, v_ut;
  if v_ut < v_in * 0.8 then raise exception 'För få låtar träffade – är potten en annan?'; end if;
end $$;
"""


def q(s):
    return "'" + s.replace("'", "''") + "'"


rader = {}
for l in open(sys.argv[1]):
    r = json.loads(l)
    lika = {c: m for (c, _), m in zip(r.get("hort", []), r.get("likhet", []))}
    r["cuts"] = [c for c in r.get("cuts", []) if (lika.get(c) or 0) >= LIKHET]
    if r["cuts"] and r["url"].startswith(PREFIX):
        rader[r["id"]] = r
print(HUVUD)
v = [
    f"({q(r['title'])},{q(r['artist'])},{str(r['sv']).lower()},{q(r['url'][len(PREFIX):])},'{{{','.join(map(str, sorted(r['cuts'])))}}}')"
    for _, r in sorted(rader.items())
]
for i in range(0, len(v), 500):
    print("insert into _sing_in values\n" + ",\n".join(v[i : i + 500]) + ";\n")
print(FOT)
print(f"{len(v)} låtar", file=sys.stderr)
