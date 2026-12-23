#!/usr/bin/env python3
"""Var ska låten tystna i Sjung vidare?

Laget ska sjunga fortsättningen, så det MÅSTE komma sjungen text direkt efter
stoppet. Skriptet lyssnar igenom varje klipp och letar upp sådana ställen:

  1. Spleeter skiljer sången från musiken.
  2. Stoppet läggs i en paus mellan två fraser, där det sjungs både före
     (laget behöver komma in i låten) och efter (det laget ska sjunga).
  3. Whisper skriver ut vad som sjungs EFTER stoppet. Blir det inte flera
     olika ord ("oh oh", "la la", visslingar, körljud) stryks punkten.
  4. Det Whisper hörde ska likna låtens riktiga text hos lrclib.net.
     Whisper hittar ibland på text ur ren musik, och det fångas här. Finns
     ingen text att jämföra med godkänns låten inte.

En låt utan godkänd punkt får inga stopp och spelas aldrig i Sjung vidare.
Tröskeln är medvetet hård: potten är stor, och en instrumental fortsättning
förstör turen.

  python scripts/analyze-vocals.py in.jsonl ut.jsonl --modeller KATALOG [-j 4]

in.jsonl: en rad per låt med minst {"url", "title", "artist"}; övriga fält följer med till
ut.jsonl tillsammans med "cuts" (godkända stopp i sekunder), "hort" (vad som
sjungs efter varje prövat stopp) och "likhet" (mot den riktiga texten). Körningen kan avbrytas och återupptas.

Modellerna hämtas från github.com/k2-fsa/sherpa-onnx/releases:
  source-separation-models/sherpa-onnx-spleeter-2stems-fp16.tar.bz2
  asr-models/sherpa-onnx-whisper-small.tar.bz2   (eller -turbo)
Kräver ffmpeg samt: pip install sherpa-onnx numpy rapidfuzz
"""
import argparse
import http.client
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from multiprocessing import Pool

import numpy as np
from rapidfuzz import fuzz

SR = 44100
HOP = 0.05
CUT_MIN, CUT_MAX = 8.0, 16.5  # facit spelar 12 s vidare, klippet är ~30 s
EFTER = 9.0  # så långt efter stoppet kontrolleras texten
MAX_CUTS = 1  # fler ger omväxling men tar längre tid; en räcker, låtar återkommer sällan
MAX_FORSOK = 3
LIKHET = 64  # rapidfuzz partial_ratio. Kalibrerat: rätt text median 86, fel låts text 99:e percentil 58

# Ord som inte är text att sjunga med i.
UTFYLLNAD = set(
    "oh ooh oooh ohh o ah aah ahh a uh uhh huh eh ey hey ay ayy yeah yea yeh ya yo woah whoa wow hmm mm mmm "
    "la na da ba doo do di du dum bam pam sha nah åh åå oj jo ja hej hoo hu ho woo woohoo uuh aj musik music "
    "singing applause instrumental foreign language".split()
)

_sep = _asr = _sv = None


def init(modeller, whisper):
    global _sep, _asr, _sv
    import sherpa_onnx as so

    sp = os.path.join(modeller, "sherpa-onnx-spleeter-2stems-fp16")
    _sep = so.OfflineSourceSeparation(
        so.OfflineSourceSeparationConfig(
            model=so.OfflineSourceSeparationModelConfig(
                spleeter=so.OfflineSourceSeparationSpleeterModelConfig(
                    vocals=f"{sp}/vocals.fp16.onnx", accompaniment=f"{sp}/accompaniment.fp16.onnx"
                ),
                num_threads=1,
            )
        )
    )
    w = os.path.join(modeller, f"sherpa-onnx-whisper-{whisper}", whisper)
    # Svenska låtar tolkas annars gärna som engelska med påhittade ord.
    _asr, _sv = (
        so.OfflineRecognizer.from_whisper(
            encoder=f"{w}-encoder.int8.onnx",
            decoder=f"{w}-decoder.int8.onnx",
            tokens=f"{w}-tokens.txt",
            language=sprak,
            tail_paddings=300,  # 35 % snabbare än standard, samma text; 100 gav bortfall
            num_threads=1,
        )
        for sprak in ("", "sv")
    )


def ladda(url):
    if re.match(r"https?://", url):
        for forsok in range(4):
            try:
                with urllib.request.urlopen(url, timeout=30) as r:
                    data = r.read()
                break
            except (OSError, http.client.HTTPException):
                if forsok == 3:
                    raise
                time.sleep(1 + forsok)
    else:
        data = open(url, "rb").read()
    # m4a kräver sökbar indata, så klippet går via en temporärfil.
    tmp = f"/tmp/klipp-{os.getpid()}"
    with open(tmp, "wb") as f:
        f.write(data)
    try:
        raw = subprocess.run(
            ["ffmpeg", "-v", "error", "-i", tmp, "-f", "f32le", "-ac", "2", "-ar", str(SR), "-"],
            capture_output=True, check=True,
        ).stdout
    finally:
        os.remove(tmp)
    return np.frombuffer(raw, np.float32).reshape(-1, 2).T.copy()


def niva(x):
    h = int(SR * HOP)
    m = x.mean(0)
    n = len(m) // h
    return 20 * np.log10(np.sqrt((m[: n * h].reshape(n, h) ** 2).mean(1)) + 1e-6)


def sjunger(sang, komp):
    """Per 50 ms: är det sång här? Relativt klippets egen sångnivå, och sången
    får inte bara vara läckage från en mycket starkare musik."""
    s, k = niva(sang), niva(komp)
    n = min(len(s), len(k))
    s, k = s[:n], k[:n]
    ref = np.percentile(s, 90)
    if ref < -38:  # i praktiken instrumentalt
        return np.zeros(n, bool)
    return (s > ref - 16) & (s > k - 16)


def kandidater(akt):
    """Pauser mellan fraser i [CUT_MIN, CUT_MAX], bäst först."""
    n = len(akt)

    def andel(a, b):
        i, j = int(max(a, 0) / HOP), int(min(b, n * HOP) / HOP)
        return akt[i:j].mean() if j > i else 0.0

    ut = []
    i = 0
    while i < n:
        if akt[i]:
            i += 1
            continue
        j = i
        while j < n and not akt[j]:
            j += 1
        a, b = i * HOP, j * HOP  # tyst i [a, b), nästa fras börjar vid b
        i = j
        if j >= n or b - a < 0.15:
            continue
        # Stoppet strax före nästa fras: hela förra frasen hörs, och laget
        # tar över precis där sången gör det.
        cut = max(a + 0.05, b - 0.25)
        if not CUT_MIN <= cut <= CUT_MAX:
            continue
        fore, efter, langt = andel(cut - 6, cut), andel(b, b + 4), andel(b, b + 8)
        if fore < 0.4 or efter < 0.6 or langt < 0.55:
            continue
        ut.append((min(b - a, 0.6) + fore * 0.5 + efter + langt, round(cut, 1)))
    ut.sort(reverse=True)
    valda = []
    for _, c in ut:
        if all(abs(c - v) >= 1.5 for v in valda):
            valda.append(c)
    return valda[:MAX_FORSOK]


def skriv_ut(asr, sang, a, b):
    st = asr.create_stream()
    st.accept_waveform(SR, sang[:, int(a * SR) : int(b * SR)].mean(0))
    asr.decode_stream(st)
    return st.result.text.strip()


def ar_text(text):
    """Minst fem riktiga ord varav minst fyra olika, och inte mest utfyllnad."""
    text = re.sub(r"\[.*?\]|\(.*?\)|\*.*?\*", " ", text.lower())
    ord_ = re.findall(r"[^\W\d_]+(?:'[^\W\d_]+)?", text)
    riktiga = [o for o in ord_ if o not in UTFYLLNAD and not re.fullmatch(r"(.{1,2})\1+", o)]
    return len(riktiga) >= 5 and len(set(riktiga)) >= 4 and len(riktiga) >= 0.5 * len(ord_)


def rensa(t):
    return " ".join(re.findall(r"[^\W_]+", re.sub(r"\[.*?\]", " ", t.lower())))


def latttext(titel, artist):
    """Låttexterna hos LRCLIB (flera inspelningar kan skilja sig), eller []."""
    q = urllib.parse.urlencode({"track_name": titel, "artist_name": artist})
    req = urllib.request.Request(
        f"https://lrclib.net/api/search?{q}", headers={"User-Agent": "latsnurran-pool-check"}
    )
    for forsok in range(3):
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                traffar = json.load(r)
            return list({rensa(t["plainLyrics"]) for t in traffar if t.get("plainLyrics")})[:5]
        except Exception:
            time.sleep(2 * (forsok + 1))
    return []


def pa_svenska(texter):
    # Pottens sv betyder svensk ARTIST – ABBA och Roxette sjunger på engelska.
    ord_ = " ".join(texter).split()
    vanliga = {"och", "jag", "är", "det", "inte", "att", "på", "som", "för", "mig", "dig", "en", "han", "hon"}
    return sum(o in vanliga for o in ord_) > 0.08 * len(ord_)


def likhet(hort, texter):
    return max((fuzz.partial_ratio(rensa(hort), t) for t in texter), default=None)


def analysera(rad):
    try:
        x = ladda(rad["url"])
        langd = x.shape[1] / SR
        stems = _sep.process(sample_rate=SR, samples=x).stems
        sang, komp = np.array(stems[0].data), np.array(stems[1].data)
        kand = [c for c in kandidater(sjunger(sang, komp)) if c + 12 <= langd + 0.5]
        facit = latttext(rad["title"], rad["artist"]) if kand and rad.get("title") else []
        asr = _sv if pa_svenska(facit) else _asr
        cuts, hort, lika = [], [], []
        for c in kand if facit else []:
            if len(cuts) == MAX_CUTS:
                break
            t = skriv_ut(asr, sang, c, c + EFTER)
            m = likhet(t, facit)
            if ar_text(t) and m is not None and m >= LIKHET:
                cuts.append(c)
            hort.append([c, t])
            lika.append(m)
        return {**rad, "cuts": cuts, "hort": hort, "likhet": lika, "kandidater": len(kand), "texter": len(facit)}
    except Exception as e:  # ett trasigt klipp ska inte stoppa körningen
        return {**rad, "fel": f"{type(e).__name__}: {e}"[:200]}


def main():
    p = argparse.ArgumentParser()
    p.add_argument("infil")
    p.add_argument("utfil")
    p.add_argument("--modeller", required=True)
    p.add_argument("--whisper", default="small")
    p.add_argument("-j", type=int, default=os.cpu_count())
    a = p.parse_args()

    klara = set()
    if os.path.exists(a.utfil):
        for l in open(a.utfil):
            r = json.loads(l)
            if "fel" not in r:  # felen (ofta nätet) får ett nytt försök
                klara.add(r["url"])
    rader = [r for r in map(json.loads, open(a.infil)) if r["url"] not in klara]
    print(f"{len(rader)} klipp kvar, {len(klara)} klara", flush=True)
    n = ok = fel = 0
    with Pool(a.j, init, (a.modeller, a.whisper)) as pool, open(a.utfil, "a") as f:
        for r in pool.imap_unordered(analysera, rader):
            n += 1
            ok += bool(r.get("cuts"))
            fel += "fel" in r
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
            f.flush()
            if n % 50 == 0:
                print(f"{n}/{len(rader)}  godkända {ok}  fel {fel}", flush=True)
    print(f"klart: {n} klipp, {ok} med text efter stoppet, {fel} fel")


if __name__ == "__main__":
    sys.exit(main())
