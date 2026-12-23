import { useCallback, useEffect, useRef, useState } from 'react'
import { useNavigate } from 'react-router-dom'
import { useNavGuard } from '../../context/NavGuardContext.jsx'
import {
  CATEGORIES,
  answerSecondsFor,
  CLIP_SECONDS,
  OBEGRANSAD,
  SPIN_MS,
  categoryOrderFor,
  selectionLabel,
  ERASE_CATEGORIES,
} from '../../lib/constants.js'
import { useGame } from '../../hooks/useGame.js'
import {
  ensureCard,
  spinWheel,
  startRandomTrack,
  pollTrackStart,
  markCross,
  unmarkCross,
  eraseCross,
  lockAnswer,
  revealAnswers,
  overrideAnswer,
  resetGame,
} from '../../lib/game.js'
import { leaveRoom } from '../../lib/rooms.js'
import { useSyncedAudio } from '../../hooks/useSyncedAudio.js'
import { serverNow, syncServerTime } from '../../lib/serverTime.js'
import DiscoWheel from '../DiscoWheel.jsx'
import CategoryBanner from '../CategoryBanner.jsx'
import RoundTimer from '../RoundTimer.jsx'
import BingoCard from '../BingoCard.jsx'
import WinBanner from '../WinBanner.jsx'
import HostLeftNotice from '../HostLeftNotice.jsx'
import VolumeControl from '../VolumeControl.jsx'
import Countdown from '../Countdown.jsx'
import AnswerPanel from '../AnswerPanel.jsx'
import TeamChat from '../TeamChat.jsx'
import HowToPlay from '../HowToPlay.jsx'
import NeonButton from '../ui/NeonButton.jsx'
import ConfirmDialog from '../ui/ConfirmDialog.jsx'

export default function GameView({ room, players, teams = [], me, isHost }) {
  const navigate = useNavigate()
  const { round, cards, answers, facit, refetch, optimisticCell, optimisticOverride } =
    useGame(room.id)
  // Svarstiden efter att låten tystnat (30 s, 60 s eller obegränsat) – värdens
  // val i lobbyn, läses av alla.
  const answerSeconds = answerSecondsFor(room)
  // Synkad uppspelning av preview-klippet (samma ljud-URL hos alla vid start_at).
  const audio = useSyncedAudio(round)

  // MÅSTE vara serverns klocka, inte enhetens. Allt härunder jämförs mot
  // timer_start_at (server-satt): nedräkningen, klippets 25s-fönster, svarstiden
  // och när svarsrutan dyker upp. Går enheten fel hamnar hela fasindelningen
  // lika mycket fel – och eftersom ljudet numera följer serverklockan skulle
  // UI och musik dessutom säga emot varandra.
  const [now, setNow] = useState(() => serverNow())
  const [wheelSpinning, setWheelSpinning] = useState(false)
  const [busy, setBusy] = useState(false)
  const [err, setErr] = useState('')
  const [markedRoundId, setMarkedRoundId] = useState(null) // runda där jag redan kryssat (optimistiskt)
  const [erasedRoundId, setErasedRoundId] = useState(null) // runda där jag redan suddat (optimistiskt)
  // Servern kan inte städa bort rounds.state = 'loading' när den ger upp:
  // felet rullar tillbaka hela anropet, inklusive raderingen av pending-raden.
  // Statusen står alltså kvar tills värden trycker igen – så overlayn har ett
  // eget tak i stället för att bli hängande för de andra spelarna.
  const [searchStale, setSearchStale] = useState(false)
  // Värden tryckte "Starta låt" och servern letar upp klippet. Visar en
  // "Gör dig redo"-overlay direkt så det inte blir en död lucka innan
  // nedräkningen (som väntar på timer_start_at).
  const [startingTrack, setStartingTrack] = useState(false)
  const [confirmLeave, setConfirmLeave] = useState(false)
  const [leaving, setLeaving] = useState(false)
  const ensured = useRef(false)
  const spunRef = useRef(0)

  // Säkerställ att jag har en bricka (täcker sena joins).
  useEffect(() => {
    if (ensured.current) return
    ensured.current = true
    ensureCard(room.id).catch(() => {})
  }, [room.id])

  // Snurr-animation: bara när en NY runda (utan låt) kommer – inte när start_track
  // uppdaterar samma runda med en låt.
  useEffect(() => {
    if (!round?.round_number || round.current_track_id) return
    if (spunRef.current === round.round_number) return
    spunRef.current = round.round_number
    setWheelSpinning(true)
    const t = setTimeout(() => setWheelSpinning(false), SPIN_MS)
    return () => clearTimeout(t)
  }, [round?.round_number, round?.current_track_id])

  const finished = room.status === 'finished'
  // Värden lämnade → spelet avslutat utan vinnare (visar notis, inte vinstbanner).
  const hostLeft = finished && room.ended_reason === 'host_left'
  // Avgörande rundan = den där spelet avgjordes. Där får kvarvarande rätt-
  // svarande fortfarande kryssa för att bli MEDVINNARE (oavgjort).
  const inDecidingRound = finished && !!round && room.winner_round_id === round.id

  // Logotypen i headern ska inte vara en tyst nödutgång ur matchen: den ställer
  // samma fråga som "Lämna". Undantaget är när värden redan har lämnat – då är
  // rummet slut och det finns inget kvar att bekräfta bort.
  const askLeave = useCallback(() => setConfirmLeave(true), [])
  useNavGuard(!hostLeft, askLeave)

  // timer_start_at sätts först när värden trycker "Starta låt" (= start_at).
  const startMs = round?.timer_start_at ? new Date(round.timer_start_at).getTime() : null
  const hasTrack = Boolean(round?.current_track_id)
  // Låten slut → svarstiden börjar. Obegränsad svarstid har ingen deadline.
  const clipEndMs = startMs != null ? startMs + CLIP_SECONDS * 1000 : null
  const timed = answerSeconds !== OBEGRANSAD
  const deadlineMs = clipEndMs != null && timed ? clipEndMs + answerSeconds * 1000 : null

  // Uppspelningsfaser (efter "Starta låt").
  const beforeStart = hasTrack && startMs != null && now < startMs
  // OBS fyra skilda begrepp som är lätta att blanda ihop:
  //   clipWindow      – klippets 25-sekundersfönster enligt klockan. Styr när
  //                     svarsrutan visas (man skriver och kan låsa in medan
  //                     låten spelar).
  //   answering       – låten har tystnat och svarstiden räknar ned. Finns
  //                     bara när värden valt en tidsgräns.
  //   clipPlaying     – låten LÅTER faktiskt. Samma fönster, men avslöjas
  //                     rundan i förtid (alla låste in) tystas låten direkt –
  //                     se useSyncedAudio – så timern och "Lyssna!" ska bort.
  //   answersRevealed – servern har avslöjat allas svar och satt facit
  //                     (rounds.answers_revealed). Styr kryss-grinden.
  // Kryss-grinden måste följa den sista – det är den mark_cross kollar. Följer
  // den klockan i stället påstår brickan "Fel svar" så fort klippet tystnat,
  // innan spelaren ens hunnit svara.
  const clipWindow =
    hasTrack && startMs != null && now >= startMs && now < clipEndMs
  const clipFinished = hasTrack && startMs != null && now >= clipEndMs
  const answersRevealed = Boolean(round?.answers_revealed)
  const clipPlaying = clipWindow && !answersRevealed
  const answering = clipFinished && !answersRevealed && deadlineMs != null && now < deadlineMs
  const timeUp = clipFinished && !answersRevealed && deadlineMs != null && now >= deadlineMs
  // Samma klocka visar först låten, sedan svarstiden.
  const remaining = clipPlaying
    ? (clipEndMs - now) / 1000
    : answering
      ? (deadlineMs - now) / 1000
      : 0

  // Klockan tickar bara medan rundans tidsfönster faktiskt betyder något:
  // från att låten fått sin timer_start_at tills svarstiden är slut. Utanför det
  // ändrar `now` ingenting som renderas – och intervallet var förut igång hela
  // matchen, även mellan rundorna och på vinstskärmen. Var 200:e ms ritades då
  // HELA spelvyn om, inklusive varje medspelares bricka på 25 rutor.
  const clockUntil = hasTrack && startMs != null ? (deadlineMs ?? clipEndMs) + 800 : null
  useEffect(() => {
    if (clockUntil == null) return undefined
    setNow(serverNow())
    const t = setInterval(() => {
      const n = serverNow()
      setNow(n)
      if (n >= clockUntil) clearInterval(t)
    }, 200)
    return () => clearInterval(t)
  }, [clockUntil])

  // Tiden ute → avslöja. Den som inte låst in står då utan svar. Värdens
  // klient gör det; är värdens telefon låst hoppar någon annan in några
  // sekunder senare (servern släpper bara in dem efter deadline, 0090).
  // Klockan mäts mot servern FÖRST: en enhet som går före skulle annars
  // avslöja rundan i förtid direkt efter en omladdning.
  const revealAtMs =
    hasTrack && !answersRevealed && room.status === 'playing' && deadlineMs != null
      ? deadlineMs + (isHost ? 700 : 4000)
      : null
  useEffect(() => {
    if (revealAtMs == null) return undefined
    let stopped = false
    let t
    let forsok = 0
    const kolla = async () => {
      if (stopped) return
      const kvar = revealAtMs - serverNow()
      if (kvar > 0) {
        t = setTimeout(kolla, Math.min(kvar, 5000))
        return
      }
      forsok += 1
      try {
        await revealAnswers(room.id)
      } catch {
        /* nytt försök nedan; värden har dessutom "Visa svar nu" */
      }
      if (!stopped && forsok < 5) t = setTimeout(kolla, 4000)
    }
    syncServerTime().then(kolla, kolla)
    return () => {
      stopped = true
      clearTimeout(t)
    }
  }, [revealAtMs, round?.id, room.id])

  // Servern letar upp klippet just nu (rounds.state, satt av start_random_track
  // i 0077). Tidigare visste bara VÄRDEN att något hände – övriga satt tysta
  // med "Värden styr rundan" tills musiken plötsligt startade.
  const searching = !hasTrack && round?.state === 'loading'
  useEffect(() => {
    setSearchStale(false)
    if (!searching) return undefined
    const t = setTimeout(() => setSearchStale(true), 45_000)
    return () => clearTimeout(t)
  }, [searching, round?.id])

  // Reservpollare. Uppslaget drivs framåt av att någon frågar servern, och
  // förut var det bara värdens flik. Bytte värden app eller låste telefonen
  // ströps timers och rundan stod still för alla. Övriga hoppar därför in efter
  // några sekunders tystnad, i lugn takt och utan att visa fel för sig själva.
  useEffect(() => {
    if (isHost || !searching || !room.id) return undefined
    let stopped = false
    const t = setTimeout(() => {
      pollTrackStart(room.id, { intervalMs: 1500, shouldStop: () => stopped }).catch(() => {})
    }, 6000)
    return () => {
      stopped = true
      clearTimeout(t)
    }
  }, [isHost, searching, room.id, round?.id])

  // Prep→nedräkning: så fort låten fått sin timer_start_at (beforeStart) eller
  // redan spelar, släpp "Gör dig redo"-overlayn så 3-2-1 tar över utan glapp.
  useEffect(() => {
    if (beforeStart || clipPlaying) setStartingTrack(false)
  }, [beforeStart, clipPlaying])

  const teamMode = Boolean(room.team_mode)
  const myTeamId = me?.team_id
  const playerName = (pid) => players.find((p) => p.id === pid)?.display_name || 'Spelare'
  const teamName = (tid) => teams.find((t) => t.id === tid)?.name || 'Lag'
  // Namnet på den enhet (lag/spelare) som en bricka tillhör.
  const cardName = (c) => (teamMode ? teamName(c.team_id) : playerName(c.player_id))

  // Lagkaptenen är den ENDA som får låsa in lagets svar (0056) – annars
  // kapplöper lagkamrater om samma ruta och den snabbaste vinner tyst.
  // "Effektiv" kapten: har kaptenen lämnat laget mitt i matchen faller laget
  // tillbaka på fri turordning, annars vore laget helt utelåst från att svara.
  // Speglar _team_captain() server-side.
  const myTeam = teamMode ? teams.find((t) => t.id === myTeamId) : null
  const captainId =
    myTeam?.captain_id && players.some((p) => p.id === myTeam.captain_id && p.team_id === myTeam.id)
      ? myTeam.captain_id
      : null
  const iMayAnswer = !teamMode || !captainId || captainId === me?.id
  const answererName = captainId && !iMayAnswer ? playerName(captainId) : null

  // "Min" bricka = mitt lags bricka (lagläge) eller min egen (solo).
  const myCard = teamMode
    ? cards.find((c) => c.team_id && c.team_id === myTeamId)
    : cards.find((c) => c.player_id === me?.id)
  const otherCards = cards.filter((c) => c.id !== myCard?.id)

  // Kategorin gäller så fort hjulet landat.
  const currentCategory = round && !wheelSpinning ? round.category : null

  // Svarsspärr: när en låt spelats får man kryssa/sudda först när svaren
  // avslöjats OCH den egna enhetens svar validerats som RÄTT (server-styrt;
  // effektiv dom = värdens override ?? auto). Speglar mark_cross/erase_cross.
  const myRoundAnswer = round
    ? answers.find(
        (a) =>
          a.round_id === round.id &&
          (teamMode ? a.team_id === myTeamId : a.player_id === me?.id),
      )
    : null
  const myAnswerCorrect = myRoundAnswer
    ? (myRoundAnswer.override_correct ?? myRoundAnswer.auto_correct) === true
    : false
  // Kryss kräver att DENNA rundas låt spelats, avslöjats och att det egna
  // svaret var rätt. Utan låt (nyss snurrat) är grinden stängd – annars kunde
  // man kryssa direkt efter snurret innan man gissat. Speglar mark_cross.
  const answerGateOk = hasTrack && answersRevealed && myAnswerCorrect
  // Sudd har en egen grind sedan bonusrutan finns (0064): den kräver bara att
  // rundan är avslöjad, inte att huvudsvaret var rätt. Vilken av de två vägarna
  // som gäller avgörs av kategorin nedan.
  const revealGateOk = hasTrack && answersRevealed
  const bonusWon = myRoundAnswer?.bonus_correct === true

  // Rätt svar ger bara ETT kryss per runda (server-styrt via round_answers.has_marked;
  // markedRoundId speglar det optimistiskt så knappen låses direkt vid klick).
  const alreadyMarkedThisRound =
    (round && markedRoundId === round.id) || myRoundAnswer?.has_marked === true

  const canMark =
    (!finished || inDecidingRound) &&
    !!currentCategory &&
    !myCard?.has_won &&
    answerGateOk &&
    !(hasTrack && alreadyMarkedThisRound)
  const canUnmark = !finished || inDecidingRound
  // Ett sudd per runda (server-styrt via round_answers.has_erased; erasedRoundId
  // speglar det optimistiskt så ett andra klick inte hinner iväg och komma
  // tillbaka som ett rött "Du har redan suddat den här rundan").
  const alreadyErasedThisRound =
    (round && erasedRoundId === round.id) || myRoundAnswer?.has_erased === true
  const canErase =
    !finished &&
    room.erase_rule_enabled &&
    revealGateOk &&
    !alreadyErasedThisRound &&
    // Årtalskategori → rundans eget svar måste vara rätt (0063).
    // Övriga → bonusrutans årsgissning måste vara rätt (0064). Speglar erase_cross.
    (ERASE_CATEGORIES.includes(currentCategory) ? myAnswerCorrect : bonusWon)

  // (Här låg en rad hjälptexter bredvid "Din bricka" – "Starta låten och gissa
  // innan ni kryssar", "Lås in ert svar…", "✓ Rätt! Kryssa en Årtal-ruta".
  // De sa i ord vad brickan och svarspanelen redan visar: rutorna man får
  // kryssa lyser i kategorifärgen och går att klicka, resten är släckta, och
  // svarspanelen har redan sagt ✓ Rätt eller ✗ Fel. Texten bytte dessutom
  // formulering fyra gånger per runda i en rad som satt intill rubriken.)

  // Snurr-spärr: lämna inte en avslöjad runda medan någon rätt-svarande ännu
  // inte kryssat (och har en ledig ruta i kategorin att kryssa). Speglar spin_wheel.
  const pendingCross = Boolean(
    round &&
      answersRevealed &&
      answers.some((a) => {
        if (a.round_id !== round.id) return false
        if ((a.override_correct ?? a.auto_correct) !== true) return false
        if (a.has_marked === true) return false
        const card = teamMode
          ? cards.find((c) => c.team_id && c.team_id === a.team_id)
          : cards.find((c) => c.player_id === a.player_id)
        return card?.grid?.some((cell) => cell.category === round.category && !cell.filled)
      }),
  )

  // Vinnare (en – eller flera vid oavgjort). Fallback till de gamla enskilda
  // kolumnerna för rum som avgjordes före tie-stödet.
  let winnerIds = Array.isArray(room.winner_unit_ids) ? room.winner_unit_ids : []
  if (winnerIds.length === 0 && finished && !hostLeft) {
    const single = teamMode ? room.winner_team_id : room.winner_player_id
    if (single) winnerIds = [single]
  }
  const winnerNames = winnerIds.map((id) => (teamMode ? teamName(id) : playerName(id)))
  // Visa vinsten först när den avgörande rundans kryss är klara – så medvinnare
  // hinner kryssa och det kan bli oavgjort.
  const decidingPending = finished && !hostLeft && pendingCross
  const showWin = finished && !hostLeft && !pendingCross

  // Värdens kontroller
  const canSpin = isHost && !finished && !wheelSpinning && !beforeStart && !clipPlaying && !answering && !timeUp && !pendingCross
  const canStartTrack = isHost && !finished && !!round && !wheelSpinning && !hasTrack && !startingTrack

  async function run(fn) {
    setErr('')
    setBusy(true)
    try {
      await fn()
    } catch (e) {
      setErr(e.message || 'Något gick fel.')
    }
    setBusy(false)
  }

  // Optimistisk åtgärd: visa ändringen lokalt direkt, skicka till servern i
  // bakgrunden (blockerar inte UI:t), backa via refetch om det blir fel.
  // useCallback: brick-komponenten är memo:ad, så handlarna måste överleva en
  // omritning – annars vore memo:n verkningslös just när det gäller som mest.
  const optimistic = useCallback(
    (applyLocal, rpc) => {
      setErr('')
      applyLocal()
      Promise.resolve()
        .then(rpc)
        .catch((e) => {
          setErr(e.message || 'Något gick fel.')
          refetch()
        })
    },
    [refetch],
  )

  const onSpin = () => run(() => spinWheel(room.id))
  // Servern väljer låt (rätt pott via rooms.swedish_mode), slår upp klippet
  // och startar det synkat hos alla – facit stannar server-side tills reveal.
  // Prep-overlayn visas från klicket tills timer_start_at kommit (då tar
  // 3-2-1-nedräkningen över, se effekten nedan) eller tills det blir fel.
  async function onStartTrack() {
    setErr('')
    setBusy(true)
    setStartingTrack(true)
    try {
      await startRandomTrack(room.id)
    } catch (e) {
      setErr(e.message || 'Något gick fel.')
      setStartingTrack(false)
      // Servern hinner inte städa bort state='loading' när den ger upp (felet
      // rullar tillbaka anropet), så overlayn hade legat kvar över felrutan.
      setSearchStale(true)
    } finally {
      setBusy(false)
    }
  }
  const myCardId = myCard?.id
  const roundId = round?.id
  const onMark = useCallback(
    (i) => {
      if (!myCardId) return
      optimistic(
        () => {
          optimisticCell(myCardId, i, true, roundId)
          if (roundId) setMarkedRoundId(roundId) // lås fler kryss direkt (ett per runda)
        },
        () => markCross(room.id, i),
      )
    },
    [myCardId, roundId, room.id, optimistic, optimisticCell],
  )
  const onUnmark = useCallback(
    (i) => {
      if (!myCardId) return
      optimistic(
        () => {
          optimisticCell(myCardId, i, false)
          setMarkedRoundId(null) // frigör rundans kryss så felklick kan läggas om
        },
        () => unmarkCross(room.id, i),
      )
    },
    [myCardId, room.id, optimistic, optimisticCell],
  )
  const onErase = useCallback(
    (cardId, i) => {
      optimistic(
        () => {
          optimisticCell(cardId, i, false)
          if (roundId) setErasedRoundId(roundId)
        },
        () => eraseCross(room.id, cardId, i),
      )
    },
    [roundId, room.id, optimistic, optimisticCell],
  )
  const onLockAnswer = (t, bonusYear = '') => run(() => lockAnswer(room.id, t, bonusYear))
  const onRevealAnswers = () => run(() => revealAnswers(room.id))
  const onOverrideAnswer = (answerId, correct) =>
    optimistic(
      () => optimisticOverride(answerId, correct),
      () => overrideAnswer(room.id, answerId, correct),
    )
  const onPlayAgain = () => run(() => resetGame(room.id, false))
  const onBackToLobby = () => run(() => resetGame(room.id, true))
  async function handleLeave() {
    setLeaving(true)
    try {
      await leaveRoom(room.id)
    } catch {
      /* navigera bort ändå */
    }
    navigate('/')
  }

  const timerColor = round ? CATEGORIES[round.category]?.hex : '#22e6e6'

  return (
    <div className="space-y-6">
      {beforeStart && <Countdown secondsToStart={(startMs - now) / 1000} />}
      {/* "Letar upp låten…" gäller numera ALLA i rummet, inte bara den som
          tryckte: startingTrack är värdens egen knapp, searching kommer från
          rundans state via realtiden. */}
      {(startingTrack || (searching && !searchStale)) && !beforeStart && !clipPlaying && (
        <Countdown preparing />
      )}

      <ConfirmDialog
        open={confirmLeave}
        busy={leaving}
        title={isHost ? 'Avsluta matchen?' : 'Lämna matchen?'}
        message={
          isHost
            ? 'Du är värd – lämnar du avslutas spelet för alla i rummet. Det går inte att ångra.'
            : 'Matchen fortsätter utan dig och din bricka försvinner.'
        }
        confirmLabel={isHost ? 'Avsluta för alla' : 'Lämna'}
        cancelLabel="Stanna kvar"
        onConfirm={handleLeave}
        onCancel={() => setConfirmLeave(false)}
      />

      <div className="flex flex-wrap items-center justify-between gap-x-3 gap-y-2">
        <div className="min-w-0">
          <p className="label">Spelar nu</p>
          <h1 className="truncate font-display text-xl text-cream sm:text-2xl">
            {room.name || 'Namnlöst rum'}
          </h1>
          {/* Urvalet stod bara i lobbyn. Mitt i spelet är "vad är det vi
              spelar på?" en fråga som återkommer – inte minst för den som
              gick med efter att värden ställt in potten. Samma text som
              lobbyns "Ert urval", t.ex. "Svenska · 1990–2015 · Pop". */}
          <p className="mt-0.5 truncate text-xs text-muted" title={selectionLabel(room)}>
            {selectionLabel(room)}
          </p>
        </div>
        <div className="flex items-center gap-2">
          <span className="chip" style={{ '--neon': '#22e6e6' }}>
            {teamMode ? `${teams.length} lag · ${players.length} spelare` : `${players.length} spelare`}
          </span>
          {/* Reglerna fanns bara på startsidan, men "vad betyder ±3 år?" ställs
              mitt i matchen. Inline-varianten: hörnet är upptaget av lagchatten. */}
          <HowToPlay placement="inline" />
          <NeonButton variant="ghost" onClick={() => setConfirmLeave(true)}>
            Lämna
          </NeonButton>
        </div>
      </div>

      {/* Ljud-upplåsning: klippet startas åt spelaren av en realtidshändelse (inget
          eget klick) → webbläsaren blockerar ljudet tills detta klick skett. Varje
          spelare klickar en gång innan spelet börjar. */}
      {!audio.ready && (
        <div
          className="panel flex flex-wrap items-center justify-between gap-3 p-4"
          style={{ '--neon': '#1ed760', borderColor: 'rgba(30,215,96,0.5)' }}
        >
          <p className="text-sm text-cream">
            🔊 <b>Aktivera ljudet</b> innan spelet börjar – annars hör du inte låten
            (webbläsaren kräver ett klick).
          </p>
          <NeonButton variant="outline" neon="#1ed760" onClick={() => audio.unlock()}>
            Aktivera ljud
          </NeonButton>
        </div>
      )}

      {hostLeft && <HostLeftNotice onBack={() => navigate('/')} />}

      {decidingPending && (
        <div
          className="panel p-4 text-center"
          style={{ borderColor: '#ffc93c', boxShadow: '0 0 30px -12px #ffc93c' }}
        >
          <p className="font-display text-lg text-cream">🏁 Avgörande runda</p>
          <p className="mt-1 text-sm text-muted">
            Alla som hade rätt måste kryssa klart – fler radkryss den här rundan blir oavgjort.
          </p>
        </div>
      )}

      {showWin && (
        <WinBanner
          winnerNames={winnerNames}
          isMe={Boolean(myCard?.has_won)}
          teamMode={teamMode}
          isHost={isHost}
          busy={busy}
          onPlayAgain={onPlayAgain}
          onBackToLobby={onBackToLobby}
        />
      )}

      {/* Scen: discokula + kategori + timer */}
      <section className="panel relative p-4 sm:p-6">
        {/* Kompakt volymkontroll i hörnet. */}
        <div className="absolute right-3 top-3 z-20">
          <VolumeControl volume={audio.volume} setVolume={audio.setVolume} />
        </div>
        <div className="flex flex-col items-center gap-4">
          <CategoryBanner round={round} spinning={wheelSpinning} />
          {/* På mobil staplas hjul + timer (ryms inte sida vid sida); på sm+ ligger de bredvid varandra. */}
          <div className="flex w-full flex-col items-center gap-4 sm:flex-row sm:justify-center sm:gap-5">
            <div className="w-full max-w-[230px] sm:max-w-[260px]">
              <DiscoWheel round={round} order={categoryOrderFor(room)} size={260} />
            </div>
            {remaining > 0 && (
              <RoundTimer
                key={clipPlaying ? 'lat' : 'svar'}
                remaining={remaining}
                total={clipPlaying ? CLIP_SECONDS : answerSeconds}
                color={timerColor}
              />
            )}
          </div>

          {clipPlaying && (
            <p className="anim-pulse neon-text font-display text-lg" style={{ '--neon': '#22e6e6' }}>
              🎵 Lyssna och gissa!
            </p>
          )}
          {answering && (
            <p className="neon-text font-display text-lg" style={{ '--neon': '#ffc93c' }}>
              ⏱ Tid kvar att svara
            </p>
          )}
          {/* Avstängt ljud ser ut precis som ett trasigt ljud: rundan rullar på
              och ingen låt hörs. Ikonen som säger det är liten och sitter i
              scenens hörn, så under klippet säger vi det rakt ut i stället –
              med vägen tillbaka på plats. */}
          {clipPlaying && audio.volume === 0 && (
            <div className="panel-inset flex flex-wrap items-center justify-center gap-3 p-3">
              <p className="text-sm text-cream">🔇 Ljudet är avstängt på den här enheten.</p>
              <NeonButton variant="outline" neon="#1ed760" onClick={() => audio.setVolume(1)}>
                Slå på ljudet
              </NeonButton>
            </div>
          )}
          {/* Facit visas inte här – det avslöjas i svarspanelen först när alla lag låst. */}
          {audio.error && (beforeStart || clipPlaying) && (
            <p className="panel-inset p-3 text-center text-sm text-magenta">⚠ {audio.error}</p>
          )}

          {isHost ? (
            <div className="flex flex-col items-center gap-2">
              <div className="flex flex-wrap justify-center gap-3">
                <NeonButton onClick={onSpin} disabled={busy || !canSpin}>
                  {wheelSpinning ? 'Snurrar…' : round ? 'Snurra igen' : 'Snurra discokulan'}
                </NeonButton>
                {canStartTrack && (
                  <NeonButton variant="outline" neon="#1ed760" onClick={onStartTrack} disabled={busy}>
                    {busy ? 'Startar…' : '▶ Starta låt'}
                  </NeonButton>
                )}
              </div>
              {pendingCross && (
                <p className="text-center text-xs text-muted">
                  ⏳ Alla som hade rätt måste kryssa innan du kan snurra igen.
                </p>
              )}
            </div>
          ) : (
            <p className="text-sm text-muted">
              {wheelSpinning
                ? 'Discokulan snurrar…'
                : beforeStart
                  ? 'Gör dig redo…'
                  : clipPlaying
                    ? 'Lyssna!'
                    : answering
                      ? 'Lås in ert svar innan tiden går ut.'
                      : 'Värden styr rundan.'}
            </p>
          )}

          {err && <p className="text-sm text-magenta">{err}</p>}
        </div>
      </section>

      {/* Svarsfas: rutan öppnas när klippet börjar spela – man både skriver OCH
          låser in medan man lyssnar. Låser alla in innan klippet är slut tystnar
          låten och facit visas direkt (servern sätter answers_revealed). */}
      {(clipWindow || clipFinished) && (
        <AnswerPanel
          round={round}
          facitMeta={facit}
          answers={answers}
          players={players}
          teams={teams}
          teamMode={teamMode}
          myUnitId={teamMode ? myTeamId : me?.id}
          isHost={isHost}
          busy={busy}
          clipPlaying={clipPlaying}
          timeUp={timeUp}
          canAnswer={iMayAnswer}
          answererName={answererName}
          eraseRuleOn={Boolean(room.erase_rule_enabled)}
          onLock={onLockAnswer}
          onReveal={onRevealAnswers}
          onOverride={onOverrideAnswer}
        />
      )}

      {/* Egen bricka */}
      <section>
        <div className="mb-2">
          <h2 className="font-display text-xl text-cream">
            {teamMode ? (myTeamId ? `Ert lag: ${teamName(myTeamId)}` : 'Din bricka') : 'Din bricka'}
          </h2>
        </div>
        {myCard ? (
          <div className="mx-auto max-w-[380px] space-y-2">
            <BingoCard
              card={myCard}
              playerName={teamMode ? teamName(myTeamId) : me?.display_name}
              isOwn
              currentCategory={currentCategory}
              canMark={canMark}
              canUnmark={canUnmark}
              unmarkableRound={round?.id}
              onMark={onMark}
              onUnmark={onUnmark}
              variant="lg"
            />
            {/* Hinten visas bara när det FINNS ett ångerbart kryss, dvs ett
                som lades den här rundan. Tidigare rundors kryss sitter fast. */}
            {canUnmark && myCard.grid?.some((cell) => cell.filled && cell.round === round?.id) && (
              <p className="text-center text-xs text-muted">
                Klickade du fel? Klicka på rundans kryss för att flytta det.
              </p>
            )}
          </div>
        ) : (
          <p className="panel p-6 text-center text-muted">Delar ut din bricka…</p>
        )}
      </section>

      {/* Övriga brickor – full insyn */}
      {otherCards.length > 0 && (
        <section>
          <h2 className="mb-2 font-display text-xl text-cream">
            {teamMode ? 'Andra lag' : 'Medspelare'}
          </h2>
          <div className="grid grid-cols-2 gap-3 sm:grid-cols-3 md:grid-cols-4">
            {otherCards.map((c) => (
              <BingoCard
                key={c.id}
                card={c}
                playerName={cardName(c)}
                currentCategory={currentCategory}
                canErase={canErase}
                onErase={onErase}
                variant="sm"
              />
            ))}
          </div>
          {canErase && (
            <p className="mt-2 text-xs text-muted">
              Suddregel aktiv: klicka ett kryss på {teamMode ? 'ett annat lags' : 'en medspelares'}{' '}
              bricka för att sudda.
            </p>
          )}
        </section>
      )}

      {/* Lagets privata chatt (bara i lagläge) – flytande, så spelet syns bakom. */}
      <TeamChat room={room} me={me} teams={teams} />
    </div>
  )
}
