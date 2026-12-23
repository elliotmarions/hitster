#!/usr/bin/env python3
"""Hur känd är varje låt i potten? Ger track_pool.hit_score för svårigheten Lätt.

Lyssningssiffror räcker inte: de är globala och gynnar nya låtar, så "Öppna
landskap" ser okänd ut bredvid vilken 2020-talslåt som helst. Därför två mått
från Deezers öppna API (ingen nyckel):

  1. Röster: i hur många spellistor ligger låten? Listorna söks fram på
     svenska och engelska ("svensktoppen", "allsång", "musikquiz", "80s
     hits" ...). Kopior av samma lista räknas en gång. Det fångar det folk
     faktiskt minns, även gamla låtar.
  2. Deezers `rank`: hur mycket låten spelas nu.

Måtten vägs ihop inom låtens årtionde och språk, så varje tid får sina egna
hits. De kändaste i varje grupp får 60–100 (= Lätt), resten 0–59.

  psql "$SUPABASE_DB_URL" -Atc "select row_to_json(t) from (select id, title,
    artist, sv, year from track_pool order by id) t" > pool.jsonl
  python3 scripts/build-hit-scores.py listor KATALOG       # ~20 min
  python3 scripts/build-hit-scores.py rank KATALOG         # ~40 min, kan återupptas
  python3 scripts/build-hit-scores.py bygg KATALOG > supabase/migrations/NNNN_hit_scores.sql

KATALOG innehåller pool.jsonl och får listor.jsonl och rank.jsonl.
"""
import collections
import json
import math
import os
import re
import sys
import threading
import time
import unicodedata
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

SVENSKA = """svensktoppen;svenska hits;svenska klassiker;allsång;svensk 80-tal;svensk 90-tal;svenska låtar
svensk musik;svensk pop;svensk rock;svenska favoriter;svenskt;svenska;dansband;dansbandshits;schlager
svensk schlager;melodifestivalen;mello;hitster;musikquiz;svensk hiphop;svensk rap;svenska 60-tal;svenska 70
svenska 80;svenska 90;svenska 00;svenska 2000;svenska 2010;tio i topp;absolute music;svensk sommar
svenska sommarlåtar;svensk fest;svenska partylåtar;studentlåtar;förfest;fest;festlåtar;sing along svenska
karaoke svenska;visor;svenska visor;svensk punk;jul svenska;svenska jullåtar;rix fm;mix megapol
topplistan sverige;top sweden;sverige topp;svenska gamla;gamla godingar;60-tal;70-tal;80-tal;90-tal;00-tal
2000-tal;10-tal;bugg;raggar;epadunk;svensk indie;bröllop;afterwork;efterfest;roadtrip svenska;bilmusik
vinyl svensk;sweden hits;swedish hits;swedish pop;swedish classics"""
ENGELSKA = """50s hits;50s rock n roll;60s hits;60s classics;70s hits;70s classics;80s hits;80s classics;90s hits
90s classics;2000s hits;00s hits;2010s hits;2010 hits;2020s hits;greatest hits of all time;best songs ever
classic rock;oldies;music quiz;pub quiz;guess the song;party hits;sing along;karaoke hits;wedding party
disco classics;rock classics;eurodance;90s dance;one hit wonders;hip hop classics;90s hip hop;rnb classics
christmas classics;billboard hits;number one hits;80s rock;motown classics;top hits 2020;top hits 2022
top hits 2024;edm classics;soft rock;ballads;punk rock classics;all time classics;throwback hits
500 greatest songs"""
MINST = 30  # lägre poäng skrivs inte ut; halverar migrationen
MAX_LISTOR = {"se": 2200, "in": 1000}

_las = threading.Lock()
_nasta = [0.0]


def hamta(url):
    """Deezer tillåter 50 anrop per 5 s; här högst 9 i sekunden."""
    for forsok in range(8):
        with _las:
            t = max(time.time(), _nasta[0])
            _nasta[0] = t + 0.112
        time.sleep(max(0, t - time.time()))
        try:
            d = json.load(urllib.request.urlopen(url, timeout=20))
            if d.get("error", {}).get("code") == 4:  # kvoten slut
                time.sleep(3)
                continue
            return d
        except Exception:
            time.sleep(1 + forsok)
    return None


def norm(s):
    s = "".join(c for c in unicodedata.normalize("NFKD", s.lower()) if not unicodedata.combining(c))
    s = re.sub(r" - .*", "", re.sub(r"\(.*?\)|\[.*?\]", "", s)).replace("&", "and")
    return re.sub(r"[^a-z0-9]", "", s)


def forsta_artist(a):
    return re.split(r"\s+(?:feat\.?|ft\.?|featuring)\s+|, | & | x ", a)[0]


def nyckel(titel, artist):
    return norm(titel) or titel.lower(), norm(forsta_artist(artist))


def las(fil):
    # En avbruten körning kan lämna en halv sista rad.
    return [json.loads(l) for l in open(fil) if l.endswith("}\n")] if os.path.exists(fil) else []


def kor_listor(kat):
    listor = {}
    jobb = [(q.strip(), g) for g, block in (("se", SVENSKA), ("in", ENGELSKA)) for q in re.split(r"[;\n]", block)]
    with ThreadPoolExecutor(8) as ex:
        svar = ex.map(lambda j: (j[1], hamta("https://api.deezer.com/search/playlist?limit=100&q=" + urllib.parse.quote(j[0]))), jobb)
        for g, d in svar:
            for x in (d or {}).get("data", []):
                if 12 <= x["nb_tracks"] <= 700:
                    listor.setdefault(x["id"], (g, x["title"], x["nb_tracks"]))
    sedda, antal, valda = set(), collections.Counter(), []
    for i, (g, t, n) in listor.items():
        if (t.lower(), n) in sedda or antal[g] >= MAX_LISTOR[g]:
            continue
        sedda.add((t.lower(), n))
        antal[g] += 1
        valda.append(i)
    print(dict(antal), file=sys.stderr)
    with open(f"{kat}/listor.jsonl", "w") as f, ThreadPoolExecutor(8) as ex:
        for i, d in ex.map(lambda i: (i, hamta(f"https://api.deezer.com/playlist/{i}/tracks?limit=700")), valda):
            if d and d.get("data"):
                tr = [(x["title"], x["artist"]["name"], x["rank"]) for x in d["data"]]
                f.write(json.dumps(dict(id=i, g=listor[i][0], t=listor[i][1], tr=tr)) + "\n")


def sla_upp(p):
    a, t = forsta_artist(p["artist"]), re.sub(r"\(.*?\)", "", p["title"]).strip() or p["title"]
    na, nt, bast, svarade = norm(a), norm(t), 0, False
    for q in (f'artist:"{a}" track:"{t}"', f"{a} {t}"):
        d = hamta("https://api.deezer.com/search?limit=25&q=" + urllib.parse.quote(q))
        if d is None:
            continue
        svarade = True
        for x in d.get("data", []):
            xa, xt = norm(x["artist"]["name"]), norm(x["title"])
            if na and xa and (na in xa or xa in na) and nt and (xt == nt or (xt.startswith(nt) and len(nt) > 5)):
                bast = max(bast, x["rank"])
        if bast:
            break
    return dict(id=p["id"], rank=bast if svarade else None)


def kor_rank(kat):
    klara = {x["id"] for x in las(f"{kat}/rank.jsonl")}
    kvar = [p for p in las(f"{kat}/pool.jsonl") if p["id"] not in klara]
    with open(f"{kat}/rank.jsonl", "a") as f, ThreadPoolExecutor(8) as ex:
        for x in ex.map(sla_upp, kvar):
            f.write(json.dumps(x) + "\n")


def antal_latta(n, sv):
    """Hur många av gruppens n låtar som är Lätt. Små grupper är redan
    handplockade; de stora har en lång svans som få känner igen. Svenska
    grupper är snävare: där tar de riktiga hitsen slut fortare."""
    return round(min(0.45 * n, 50 + 0.13 * n) if sv else min(0.6 * n, 60 + 0.2 * n))


def poangsatt(kat):
    pool = las(f"{kat}/pool.jsonl")
    rank = {x["id"]: x["rank"] or 0 for x in las(f"{kat}/rank.jsonl")}
    index = collections.defaultdict(list)
    for p in pool:
        index[nyckel(p["title"], p["artist"])].append(p["id"])
    roster, sedda = collections.defaultdict(collections.Counter), set()
    for l in las(f"{kat}/listor.jsonl"):
        traff = set()
        for titel, artist, r in l["tr"]:
            for i in index.get(nyckel(titel, artist), ()):
                traff.add(i)
                rank[i] = max(rank.get(i, 0), r)
        if len(traff) >= 3 and frozenset(traff) not in sedda:
            sedda.add(frozenset(traff))
            for i in traff:
                roster[i][l["g"]] += 1
    grupper = collections.defaultdict(list)
    for p in pool:
        p["se"], p["in"], p["rank"] = roster[p["id"]]["se"], roster[p["id"]]["in"], rank.get(p["id"], 0)
        # Svenska listor väger tyngst: det är här spelet spelas.
        p["v"] = math.log1p(p["se"] + 0.5 * p["in"])
        grupper[p["sv"], max(1950, p["year"] // 10 * 10)].append(p)
    for (sv, _), g in grupper.items():
        mv, mr = max(p["v"] for p in g) or 1, max(p["rank"] for p in g) or 1
        for p in g:
            p["m"] = 0.7 * p["v"] / mv + 0.3 * p["rank"] / mr
        g.sort(key=lambda p: -p["m"])
        latta = antal_latta(len(g), sv)
        for i, p in enumerate(g):
            p["score"] = round(100 - 40 * i / latta) if i < latta else round(59 * (len(g) - i - 1) / max(1, len(g) - latta))
            # Avrundningen får inte flytta någon över gränsen.
            p["score"] = max(60, p["score"]) if i < latta else min(59, p["score"])
    return pool


def q(s):
    return "'" + s.replace("'", "''") + "'"


HUVUD = """-- =====================================================================
--  LÅTSNURRAN – hur känd varje låt är
--
--  GENERERAD av scripts/build-hit-scores.py – ändra inte för hand.
--
--  hit_score  0–100 inom låtens årtionde och språk. 60 och uppåt är de
--             kända låtarna som Lätt drar i Sjung vidare. Räknat på hur många spellistor
--             (svensktoppen, allsång, musikquiz, 80s hits ...) låten ligger
--             i och hur mycket den spelas på Deezer. NULL = inte mätt,
--             eller så okänd (under 30) att siffran inte spelar någon roll.
--
--  Ofarlig ensam: inget läser kolumnen förrän 0095. Idempotent.
-- =====================================================================

alter table public.track_pool
  add column if not exists hit_score smallint;

create temp table _hit_in (sv boolean, score smallint, title text, artist text) on commit drop;
"""
FOT = """
-- Nyckeln från pottens unika index, uträknad en gång per rad.
create temp table _hit_nyckel on commit drop as
  select public._track_dedup_key(title, artist) as nyckel, sv, max(score) as score from _hit_in group by 1, 2;

update public.track_pool set hit_score = null where hit_score is not null;

update public.track_pool tp
   set hit_score = h.score
  from _hit_nyckel h
 where public._track_dedup_key(tp.title, tp.artist) = h.nyckel and tp.sv = h.sv;

do $$
declare v_in int; v_ut int;
begin
  select count(*) into v_in from _hit_nyckel;
  select count(*) into v_ut from public.track_pool where hit_score is not null;
  raise notice 'Kända låtar: % poäng in, % låtar fick poäng', v_in, v_ut;
  if v_ut < v_in * 0.8 then raise exception 'För få låtar träffade – är potten en annan?'; end if;
end $$;
"""


def kor_bygg(kat):
    rader = [f"({str(p['sv']).lower()},{p['score']},{q(p['title'])},{q(p['artist'])})"
             for p in sorted(poangsatt(kat), key=lambda p: p["id"]) if p["score"] >= MINST]
    print(HUVUD)
    for i in range(0, len(rader), 1000):
        print("insert into _hit_in values\n" + ",\n".join(rader[i : i + 1000]) + ";\n")
    print(FOT)


if __name__ == "__main__":
    {"listor": kor_listor, "rank": kor_rank, "bygg": kor_bygg}[sys.argv[1]](sys.argv[2])
