import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';

import '../core/date_utils.dart';
import '../core/formulas.dart';
import '../core/injury.dart';
import '../core/superset.dart';
import 'enums.dart';
import 'seed/content_i18n.dart';
import 'seed/plan_templates.dart';
import 'seed/program_fit.dart';
import 'seed/seed_data.dart';
import 'seed/seed_instructions.dart';
import 'tables.dart';

export 'enums.dart';

part 'database.g.dart';

/// Max. délka poznámky ke cviku (moje i v plánu). Stejná hodnota je ve
/// sdíleném balíčku jako coachExerciseNoteMax (plán od trenéra).
const exerciseNoteMax = 300;

/// Poznámka oříznutá na [exerciseNoteMax] znaků.
String clipNote(String text) {
  final t = text.trim();
  return t.length > exerciseNoteMax ? t.substring(0, exerciseNoteMax) : t;
}

/// Zraněné partie období (prázdné u ostatních typů nebo když nejsou zadané).
extension PeriodInjuryX on Period {
  Set<MuscleGroup> get injuredGroups => decodeMuscleGroups(muscleGroups);
}

/// Cvik v plánu spolu s daty cviku a jeho cílovými sériemi.
typedef PlanItem = ({PlanExercise item, Exercise exercise, List<PlanSet> sets});

/// Cílová série při ukládání z editoru (bez ID).
/// [isDrop] = drop série (navazuje bez pauzy s nižší vahou, v8).
typedef PlanSetDraft = ({
  int reps,
  double? weightKg,
  bool isWarmup,
  bool isDrop,
});

/// Osobní rekord cviku: nejtěžší série ([value] z [recordValue] – váha,
/// při shodě víc opakování) a údaje o ní.
typedef ExerciseRecord = ({
  double value,
  double weightKg,
  int reps,
  DateTime date,
});

/// Domácí rutina (plán B) s cviky v pořadí.
typedef HomeRoutineWithExercises = ({
  HomeRoutine routine,
  List<({Exercise exercise, int workSeconds, int restSeconds})> items,
});

/// Naplánovaný trénink v konkrétní den.
/// Trénink naplánovaný na den: [minutes] = čas (z kalendáře, jinak čas
/// plánu, null = bez času), [scheduleId] = záznam v ScheduledWorkouts
/// u tréninku přidaného do kalendáře nebo odloženého (null = pravidelný).
typedef PlannedWorkout = ({
  DateTime day,
  WorkoutPlan plan,
  int? minutes,
  int? scheduleId,
});

/// Čas tréninku přidaného do kalendáře (minuty od půlnoci), null = bez
/// času nebo jiný záznam (odložení).
int? scheduledMinutesOf(ScheduledWorkout? s) {
  if (s == null || s.status != ScheduleStatus.added) return null;
  final m = s.scheduledAt.hour * 60 + s.scheduledAt.minute;
  return m == 0 ? null : m;
}

/// Bod časové řady pro grafy.
typedef SeriesPoint = ({DateTime x, double y});

/// Řádek historie tréninků.
typedef SessionSummary = ({
  int id,
  DateTime startedAt,
  DateTime? endedAt,
  SessionKind kind,
  String? planName,
  int setCount,
  double volumeKg,
});

@DriftDatabase(
  tables: [
    UserProfiles,
    Exercises,
    WorkoutPlans,
    PlanExercises,
    PlanSets,
    WorkoutSessions,
    SetEntries,
    WaterEntries,
    BodyWeightEntries,
    Periods,
    ScheduledWorkouts,
    HomeRoutines,
    HomeRoutineExercises,
    CalendarLinks,
    CoachCalendarEvents,
    Challenges,
    Achievements,
    ProgressionEvents,
    RecoveryDays,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase([QueryExecutor? executor])
      : super(
          executor ??
              driftDatabase(
                name: 'fitness_app',
                // Webová verze (docs/web_app.md): soubory připraví
                // tool/build_web.dart.
                web: DriftWebOptions(
                  sqlite3Wasm: Uri.parse('sqlite3.wasm'),
                  driftWorker: Uri.parse('drift_worker.js'),
                ),
              ),
        );

  static const _profileId = 1;

  @override
  int get schemaVersion => 27;

  /// Výchozí série pro nově přidaný cvik: 3 × 10.
  static const defaultPlanSets = <PlanSetDraft>[
    (reps: 10, weightKg: null, isWarmup: false, isDrop: false),
    (reps: 10, weightKg: null, isWarmup: false, isDrop: false),
    (reps: 10, weightKg: null, isWarmup: false, isDrop: false),
  ];

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
          await _seed();
        },
        onUpgrade: (m, from, to) async {
          if (from < 2) {
            // Verze 2: cíle po sériích. Stávající „N × opakování“ převedeme
            // na N stejných sérií, aby uživatelé o nic nepřišli.
            await m.createTable(planSets);
            // Jen sloupce, které ve verzi 1 existovaly (novější sloupce
            // přidávají až další kroky migrace).
            final items = await customSelect(
              'SELECT id, target_sets, target_reps FROM plan_exercises',
            ).get();
            for (final it in items) {
              final targetSets = it.read<int>('target_sets');
              for (var i = 0; i < targetSets; i++) {
                await into(planSets).insert(PlanSetsCompanion.insert(
                  planExerciseId: it.read<int>('id'),
                  position: i,
                  reps: it.read<int>('target_reps'),
                ));
              }
            }
          }
          if (from < 3) {
            // Verze 3: volba sledovaných modulů a úvodní průvodce.
            await m.addColumn(userProfiles, userProfiles.trackWater);
            await m.addColumn(userProfiles, userProfiles.trackWeight);
            await m.addColumn(userProfiles, userProfiles.trackPeriods);
            await m.addColumn(userProfiles, userProfiles.showCalories);
            await m.addColumn(userProfiles, userProfiles.onboardingDone);
          }
          if (from < 4) {
            // Verze 4: připomínky, kalendář, rozšířená knihovna cviků.
            await m.addColumn(
                userProfiles, userProfiles.morningReminderEnabled);
            await m.addColumn(userProfiles, userProfiles.waterRemindersEnabled);
            await m.addColumn(userProfiles, userProfiles.calendarSyncEnabled);
            await m.createTable(calendarLinks);
            await _syncSeedExercises();
          }
          if (from < 5) {
            // Verze 5: zranění s konkrétní partií.
            await m.addColumn(periods, periods.muscleGroups);
          }
          if (from < 6) {
            // Verze 6: funkce v2 a v3.
            for (final c in [
              userProfiles.calendarReadEnabled,
              userProfiles.healthSyncEnabled,
              userProfiles.waterReminderStartMinutes,
              userProfiles.waterReminderEndMinutes,
              userProfiles.waterReminderIntervalMinutes,
              userProfiles.glassMl,
              userProfiles.bottleMl,
              userProfiles.shareRecordsWithFriends,
              userProfiles.shareWorkoutStatsWithFriends,
            ]) {
              await m.addColumn(userProfiles, c);
            }
            await m.addColumn(
                workoutSessions, workoutSessions.healthExportedAt);
            await m.createTable(challenges);
          }
          if (from < 7) {
            // Verze 7: cviky se zátěží pro žebříček posilovny
            // (weighted_pull_up, weighted_dips).
            await _syncSeedExercises();
          }
          if (from < 8) {
            // Verze 8: supersérie, drop série a pocit po tréninku
            // (model únavy svalů).
            await m.addColumn(planExercises, planExercises.supersetGroup);
            // Při přechodu z verze 1 vznikla tabulka plan_sets výše už
            // s novým sloupcem.
            if (from >= 2) await m.addColumn(planSets, planSets.isDrop);
            await m.addColumn(setEntries, setEntries.isDrop);
            await m.addColumn(setEntries, setEntries.supersetGroup);
            await m.addColumn(workoutSessions, workoutSessions.feeling);
          }
          if (from < 9) {
            // Verze 9: vzhled (světlý / tmavý / podle systému), tón zpráv
            // (přátelský / přísný trenér) a odznaky.
            await m.addColumn(userProfiles, userProfiles.themeMode);
            await m.addColumn(userProfiles, userProfiles.coachTone);
            await m.createTable(achievements);
          }
          if (from < 10) {
            // Verze 10: automatická progrese – rozsah opakování, přírůstek
            // a přepínač u cviku v plánu, režim v profilu a historie změn.
            await m.addColumn(planExercises, planExercises.repRangeMin);
            await m.addColumn(planExercises, planExercises.repRangeMax);
            await m.addColumn(
                planExercises, planExercises.progressionIncrementKg);
            await m.addColumn(planExercises, planExercises.autoProgression);
            await m.addColumn(userProfiles, userProfiles.progressionMode);
            await m.createTable(progressionEvents);
          }
          if (from < 11) {
            // Verze 11: Premium na půl roku zdarma pro první uživatele.
            await m.addColumn(userProfiles, userProfiles.premiumGiftUntil);
          }
          if (from < 12) {
            // Verze 12: přesnější partie (stehna, hamstringy, lýtka,
            // předloktí, trapézy, spodní záda). Vestavěné cviky dostanou
            // přesnou partii, odznak „mistr nohou“ se převede na stehna.
            await remapBuiltInMuscleGroups();
          }
          if (from < 13) {
            // Verze 13: cviky na trapézy, předloktí a spodní záda
            // (krčení ramen, zápěstní zdvihy, vis, hyperextenze…).
            await _syncSeedExercises();
          }
          if (from < 14) {
            // Verze 14: automatické pauzy podle cviku a zaměření tréninku
            // (síla / svaly / kondice), volitelné pohlaví v profilu.
            await m.addColumn(userProfiles, userProfiles.sex);
            await m.addColumn(userProfiles, userProfiles.trainingFocus);
            await m.addColumn(planExercises, planExercises.restAuto);
            await m.addColumn(workoutSessions, workoutSessions.focus);
            await markCustomPlanRests();
          }
          if (from < 15) {
            // Verze 15: knihovna rozšířená na 170 cviků (stroje, varianty,
            // kladky, kardio stroje, střed těla).
            await _syncSeedExercises();
          }
          if (from < 16) {
            // Verze 16: plány od trenéra a ze sdíleného odkazu
            // (modul coach, docs/coach.md).
            await m.addColumn(workoutPlans, workoutPlans.remoteId);
            await m.addColumn(workoutPlans, workoutPlans.remoteVersion);
            await m.addColumn(workoutPlans, workoutPlans.remoteFrom);
          }
          if (from < 17) {
            // Verze 17: poznámky ke cvikům (moje u cviku, v plánu
            // i od trenéra).
            await m.addColumn(exercises, exercises.note);
            await m.addColumn(planExercises, planExercises.note);
          }
          if (from < 18) {
            // Verze 18: vlastní název události v kalendáři.
            await m.addColumn(userProfiles, userProfiles.calendarTitle);
          }
          if (from < 19) {
            // Verze 19: události v kalendáři pro tréninky s trenérem.
            await m.createTable(coachCalendarEvents);
          }
          if (from < 20) {
            // Verze 20: motiv vzhledu. Dosavadní uživatelé zůstanou
            // u Původního vzhledu (i se svým světlým / tmavým režimem),
            // Klasik je výchozí jen pro nové instalace (docs/skins.md).
            await m.addColumn(userProfiles, userProfiles.skin);
            await customStatement("UPDATE user_profiles SET skin = 'original'");
          }
          if (from >= 19 && from < 21) {
            // Verze 21: začátek termínu u událostí tréninků s trenérem
            // (tabulka vytvořená migrací v19 výše už sloupec má).
            await m.addColumn(coachCalendarEvents, coachCalendarEvents.startAt);
          }
          if (from < 22) {
            // Verze 22: půlrok Premium zdarma běží až od spuštění Premium.
            // Kdo už dostal dárek s datem, je první uživatel (datum slibu
            // ≈ konec dárku − 183 dní; data jsou v sekundách).
            await m.addColumn(userProfiles, userProfiles.premiumEarlyAt);
            await customStatement(
              'UPDATE user_profiles SET premium_early_at = premium_gift_until - 15811200 '
              'WHERE premium_gift_until IS NOT NULL',
            );
          }
          if (from < 23) {
            // Verze 23: zaměření plánu (síla / svaly / výdrž) – programy
            // podle cíle. Starší plány ho nemají (= cíl z profilu).
            await m.addColumn(workoutPlans, workoutPlans.focus);
          }
          if (from < 24) {
            // Verze 24: regenerace a tep z hodinek a prstenů (spánek, HRV,
            // klidový tep, tep během tréninku) a lehčí trénink.
            await m.addColumn(userProfiles, userProfiles.healthReadEnabled);
            await m.addColumn(workoutSessions, workoutSessions.avgHeartRate);
            await m.addColumn(workoutSessions, workoutSessions.maxHeartRate);
            await m.addColumn(workoutSessions, workoutSessions.heartRateZones);
            await m.addColumn(workoutSessions, workoutSessions.heartRateKcal);
            await m.addColumn(workoutSessions, workoutSessions.light);
            await m.createTable(recoveryDays);
          }
          if (from < 25) {
            // Verze 25: úroveň pokročilosti, počet tréninků týdně a délka
            // tréninku. Stávající uživatel s aspoň 50 dokončenými tréninky
            // začne jako mírně pokročilý.
            await m.addColumn(userProfiles, userProfiles.experienceLevel);
            await m.addColumn(userProfiles, userProfiles.experienceSince);
            await m.addColumn(userProfiles, userProfiles.experiencePromptAt);
            await m.addColumn(userProfiles, userProfiles.trainingDaysPerWeek);
            await m.addColumn(userProfiles, userProfiles.sessionMinutes);
            await customStatement(
              'UPDATE user_profiles SET experience_level = 1 WHERE '
              '(SELECT COUNT(*) FROM workout_sessions '
              'WHERE ended_at IS NOT NULL) >= 50',
            );
          }
          if (from < 26) {
            // Verze 26: připomínky pití podle toho, kolik chybí, do večerky
            // mínus pauza před spaním. Kdo měl vlastní konec připomínek
            // (výchozí byl 20:00), má večerku o 1,5 h později.
            await m.addColumn(userProfiles, userProfiles.bedtimeMinutes);
            await m.addColumn(
                userProfiles, userProfiles.waterStopBeforeBedMinutes);
            await customStatement(
              'UPDATE user_profiles SET bedtime_minutes = '
              'MIN(water_reminder_end_minutes + 90, 1435) '
              'WHERE water_reminder_end_minutes != 1200',
            );
          }
          if (from < 27) {
            // Verze 27: cviky odebrané z rozpracovaného tréninku přejetím.
            await m.addColumn(workoutSessions, workoutSessions.skippedBlocks);
          }
        },
        beforeOpen: (details) async {
          await customStatement('PRAGMA foreign_keys = ON');
        },
      );

  Future<void> _seed() async {
    await into(userProfiles)
        .insert(const UserProfilesCompanion(id: Value(_profileId)));

    final idsBySlug = await _syncSeedExercises();

    for (final r in seedHomeRoutines) {
      final routineId = await into(homeRoutines).insert(
        HomeRoutinesCompanion.insert(
          slug: Value(r.slug),
          nameEn: r.nameEn,
          nameCs: r.nameCs,
          targetMuscleGroup: r.target,
        ),
      );
      for (var i = 0; i < r.exerciseSlugs.length; i++) {
        await into(homeRoutineExercises).insert(
          HomeRoutineExercisesCompanion.insert(
            routineId: routineId,
            exerciseId: idsBySlug[r.exerciseSlugs[i]]!,
            position: i,
            workSeconds: Value(r.workSeconds),
            restSeconds: Value(r.restSeconds),
          ),
        );
      }
    }
  }

  /// Vestavěným cvikům se souhrnnou partií „nohy“ nastaví přesnou partii
  /// podle seed_data.dart (verze schématu 12) a převede odznak mistra nohou.
  /// Volá se i po obnovení starší zálohy. Partie, kterou uživatel u cviku
  /// změnil na jinou, zůstane.
  Future<void> remapBuiltInMuscleGroups() async {
    for (final e in seedExercises) {
      if (e.muscleGroup == MuscleGroup.legs) continue;
      await (update(exercises)
            ..where((x) =>
                x.slug.equals(e.slug) &
                x.muscleGroup.equalsValue(MuscleGroup.legs)))
          .write(ExercisesCompanion(muscleGroup: Value(e.muscleGroup)));
    }
    // Odznak „mistr partie: nohy“ → „stehna“ (nohy se už nehodnotí).
    await customStatement(
      "UPDATE achievements SET code = 'mastery_quads' "
      "WHERE code = 'mastery_legs' AND NOT EXISTS "
      "(SELECT 1 FROM achievements WHERE code = 'mastery_quads')",
    );
  }

  /// Pauzy z hotových programů do verze 14 (slug → hodnoty). Pauza, která
  /// se od nich i od výchozích 90 s liší, je uživatelova vlastní.
  static const _legacyTemplateRests = <String, Set<int>>{
    'back_squat': {120, 150},
    'bench_press': {120, 150},
    'deadlift': {150},
    'romanian_deadlift': {120},
    'barbell_row': {120},
    'pull_up': {120},
    'barbell_curl': {60},
    'dumbbell_curl': {60},
    'triceps_pushdown': {60},
    'lateral_raise': {60},
    'face_pull': {60},
    'leg_curl': {60},
    'leg_extension': {60},
    'calf_raise': {60},
    'cable_crunch': {60},
    'hanging_leg_raise': {60},
    'plank': {45},
  };

  /// Přechod na automatické pauzy (verze 14, i po obnovení starší
  /// zálohy): pauzy, které uživatel sám nezměnil (výchozích 90 s nebo
  /// hodnota z hotového programu), se počítají automaticky; vlastní
  /// pauzy zůstanou ruční.
  Future<void> markCustomPlanRests() async {
    final rows = await customSelect(
      'SELECT pe.id AS id, pe.rest_seconds AS rest, e.slug AS slug '
      'FROM plan_exercises pe JOIN exercises e ON e.id = pe.exercise_id',
    ).get();
    for (final r in rows) {
      final rest = r.read<int>('rest');
      final slug = r.readNullable<String>('slug');
      final untouched =
          rest == 90 || (_legacyTemplateRests[slug]?.contains(rest) ?? false);
      await (update(planExercises)
            ..where((x) => x.id.equals(r.read<int>('id'))))
          .write(PlanExercisesCompanion(restAuto: Value(untouched)));
    }
  }

  /// Doplní vestavěné cviky, které v databázi chybí (např. po obnovení
  /// zálohy ze starší verze aplikace).
  Future<void> syncBuiltInExercises() => _syncSeedExercises();

  /// Doplní chybějící vestavěné cviky a aktualizuje jejich názvy a návody.
  /// Je idempotentní – lze volat opakovaně. Vrací ID cviků podle slugu.
  Future<Map<String, int>> _syncSeedExercises() async {
    final existing = {
      for (final e
          in await (select(exercises)..where((e) => e.slug.isNotNull())).get())
        e.slug!: e.id,
    };
    for (final e in seedExercises) {
      final instr = seedInstructions[e.slug];
      final id = existing[e.slug];
      if (id == null) {
        existing[e.slug] = await into(exercises).insert(
          ExercisesCompanion.insert(
            slug: Value(e.slug),
            nameEn: e.nameEn,
            nameCs: e.nameCs,
            muscleGroup: e.muscleGroup,
            equipment: e.equipment,
            type: e.type,
            met: Value(e.met),
            instructionsEn: Value(instr?.$1),
            instructionsCs: Value(instr?.$2),
          ),
        );
      } else {
        await (update(exercises)..where((x) => x.id.equals(id))).write(
          ExercisesCompanion(
            nameEn: Value(e.nameEn),
            nameCs: Value(e.nameCs),
            instructionsEn: Value(instr?.$1),
            instructionsCs: Value(instr?.$2),
          ),
        );
      }
    }
    return existing;
  }

  // ---------------------------------------------------------------------
  // Profil
  // ---------------------------------------------------------------------

  Stream<UserProfile> watchProfile() =>
      (select(userProfiles)..where((u) => u.id.equals(_profileId)))
          .watchSingle();

  /// Uloží libovolnou změnu profilu (jméno, moduly, průvodce…).
  Future<void> updateProfile(UserProfilesCompanion changes) =>
      (update(userProfiles)..where((u) => u.id.equals(_profileId)))
          .write(changes);

  Future<void> updateWaterGoal(int ml) =>
      (update(userProfiles)..where((u) => u.id.equals(_profileId)))
          .write(UserProfilesCompanion(waterGoalMl: Value(ml)));

  // ---------------------------------------------------------------------
  // Cviky
  // ---------------------------------------------------------------------

  /// Pozn.: SQLite `lower()` nepřevádí české znaky s diakritikou,
  /// proto hledání „Ř“ vs „ř“ nemusí fungovat. Vyřešíme později
  /// normalizovaným sloupcem pro vyhledávání.
  Stream<List<Exercise>> watchExercises({
    String query = '',
    MuscleGroup? group,
  }) {
    final q = select(exercises);
    // Filtr „nohy“ ukáže i stehna, hamstringy a lýtka.
    if (group != null) {
      q.where((e) => e.muscleGroup.isInValues({group, ...group.specific}));
    }
    // Hledá se v Dartu, aby šlo najít cvik podle názvu v kterémkoli
    // jazyce aplikace a bez ohledu na diakritiku.
    if (query.trim().isEmpty) return q.watch();
    return q.watch().map((list) => [
          for (final e in list)
            if (exerciseMatchesQuery(
              slug: e.slug,
              nameEn: e.nameEn,
              nameCs: e.nameCs,
              query: query,
            ))
              e,
        ]);
  }

  Stream<Exercise?> watchExercise(int id) =>
      (select(exercises)..where((e) => e.id.equals(id))).watchSingleOrNull();

  // ---------------------------------------------------------------------
  // Pitný režim
  // ---------------------------------------------------------------------

  Stream<int> watchWaterTotal(DateTime day) {
    final total = waterEntries.amountMl.sum();
    final q = selectOnly(waterEntries)
      ..addColumns([total])
      ..where(waterEntries.loggedAt.isBiggerOrEqualValue(startOfDay(day)) &
          waterEntries.loggedAt.isSmallerThanValue(endOfDayExclusive(day)));
    return q.map((row) => row.read(total) ?? 0).watchSingle();
  }

  /// Kdy bylo v den [day] naposledy zapsané pití (null = zatím nic).
  Future<DateTime?> lastWaterAt(DateTime day) async {
    final latest = waterEntries.loggedAt.max();
    final q = selectOnly(waterEntries)
      ..addColumns([latest])
      ..where(waterEntries.loggedAt.isBiggerOrEqualValue(startOfDay(day)) &
          waterEntries.loggedAt.isSmallerThanValue(endOfDayExclusive(day)));
    return (await q.getSingle()).read(latest);
  }

  Future<void> addWater(int ml) => into(waterEntries).insert(
        WaterEntriesCompanion.insert(loggedAt: DateTime.now(), amountMl: ml),
      );

  /// Smaže poslední dnešní záznam (tlačítko „Zpět“ při překliknutí).
  Future<void> undoLastWater() async {
    final now = DateTime.now();
    final last = await (select(waterEntries)
          ..where((w) => w.loggedAt.isBiggerOrEqualValue(startOfDay(now)))
          ..orderBy([(w) => OrderingTerm.desc(w.loggedAt)])
          ..limit(1))
        .getSingleOrNull();
    if (last != null) {
      await (delete(waterEntries)..where((w) => w.id.equals(last.id))).go();
    }
  }

  // ---------------------------------------------------------------------
  // Tělesná váha
  // ---------------------------------------------------------------------

  Stream<BodyWeightEntry?> watchLatestWeight() => (select(bodyWeightEntries)
        ..orderBy([(b) => OrderingTerm.desc(b.day)])
        ..limit(1))
      .watchSingleOrNull();

  /// Uloží váhu pro daný den; pokud už záznam existuje, přepíše ho.
  Future<void> logWeight(DateTime day, double kg) =>
      into(bodyWeightEntries).insert(
        BodyWeightEntriesCompanion.insert(day: startOfDay(day), weightKg: kg),
        onConflict: DoUpdate(
          (old) => BodyWeightEntriesCompanion(weightKg: Value(kg)),
          target: [bodyWeightEntries.day],
        ),
      );

  // ---------------------------------------------------------------------
  // Období
  // ---------------------------------------------------------------------

  /// Právě probíhající období (nejnověji začaté), nebo null.
  Stream<Period?> watchActivePeriod(DateTime now) => (select(periods)
        ..where((p) =>
            p.startDate.isSmallerOrEqualValue(now) &
            (p.endDate.isNull() |
                p.endDate.isBiggerOrEqualValue(startOfDay(now))))
        ..orderBy([(p) => OrderingTerm.desc(p.startDate)])
        ..limit(1))
      .watchSingleOrNull();

  Stream<List<Period>> watchPeriods() =>
      (select(periods)..orderBy([(p) => OrderingTerm.desc(p.startDate)]))
          .watch();

  Future<int> addPeriod({
    required PeriodType type,
    required DateTime start,
    DateTime? end,
    String? note,
    Set<MuscleGroup> muscleGroups = const {},
  }) =>
      into(periods).insert(PeriodsCompanion.insert(
        type: type,
        startDate: startOfDay(start),
        endDate: Value(end == null ? null : startOfDay(end)),
        note: Value(note),
        muscleGroups: Value(_injuryGroups(type, muscleGroups)),
      ));

  static String? _injuryGroups(PeriodType type, Set<MuscleGroup> groups) =>
      type == PeriodType.injury ? encodeMuscleGroups(groups) : null;

  Future<void> updatePeriod(
    int id, {
    required PeriodType type,
    required DateTime start,
    DateTime? end,
    String? note,
    Set<MuscleGroup> muscleGroups = const {},
  }) =>
      (update(periods)..where((p) => p.id.equals(id))).write(PeriodsCompanion(
        type: Value(type),
        startDate: Value(startOfDay(start)),
        endDate: Value(end == null ? null : startOfDay(end)),
        note: Value(note),
        muscleGroups: Value(_injuryGroups(type, muscleGroups)),
      ));

  /// Ukončí probíhající období k danému dni.
  Future<void> endPeriod(int id, DateTime day) =>
      (update(periods)..where((p) => p.id.equals(id)))
          .write(PeriodsCompanion(endDate: Value(startOfDay(day))));

  Future<void> deletePeriod(int id) =>
      (delete(periods)..where((p) => p.id.equals(id))).go();

  // ---------------------------------------------------------------------
  // Plánování dne: odložení a vynechání tréninku
  // ---------------------------------------------------------------------

  Stream<List<ScheduledWorkout>> watchScheduledForDay(DateTime day) =>
      (select(scheduledWorkouts)
            ..where((s) =>
                s.scheduledAt.isBiggerOrEqualValue(startOfDay(day)) &
                s.scheduledAt.isSmallerThanValue(endOfDayExclusive(day))))
          .watch();

  /// Odloží trénink z [day] na následující den.
  Future<void> postponePlan(int planId, DateTime day) => transaction(() async {
        await into(scheduledWorkouts).insert(ScheduledWorkoutsCompanion.insert(
          planId: planId,
          scheduledAt: startOfDay(day),
          status: const Value(ScheduleStatus.moved),
        ));
        await into(scheduledWorkouts).insert(ScheduledWorkoutsCompanion.insert(
          planId: planId,
          scheduledAt: endOfDayExclusive(day),
          status: const Value(ScheduleStatus.planned),
        ));
      });

  /// Označí trénink v daný den jako vynechaný.
  Future<void> skipPlan(int planId, DateTime day) =>
      into(scheduledWorkouts).insert(ScheduledWorkoutsCompanion.insert(
        planId: planId,
        scheduledAt: startOfDay(day),
        status: const Value(ScheduleStatus.skipped),
      ));

  /// Vrátí odložení/vynechání tréninku v daný den (včetně přesunu na zítřek).
  Future<void> undoPlanChange(int planId, DateTime day) =>
      transaction(() async {
        final moved = await (select(scheduledWorkouts)
              ..where((s) =>
                  s.planId.equals(planId) &
                  s.status.equalsValue(ScheduleStatus.moved) &
                  s.scheduledAt.equals(startOfDay(day))))
            .get();
        await (delete(scheduledWorkouts)
              ..where((s) =>
                  s.planId.equals(planId) &
                  s.scheduledAt.equals(startOfDay(day)) &
                  (s.status.equalsValue(ScheduleStatus.moved) |
                      s.status.equalsValue(ScheduleStatus.skipped))))
            .go();
        if (moved.isNotEmpty) {
          final tomorrow = endOfDayExclusive(day);
          final planned = await (select(scheduledWorkouts)
                ..where((s) =>
                    s.planId.equals(planId) &
                    s.status.equalsValue(ScheduleStatus.planned) &
                    s.scheduledAt.equals(tomorrow))
                ..limit(1))
              .getSingleOrNull();
          if (planned != null) {
            await (delete(scheduledWorkouts)
                  ..where((s) => s.id.equals(planned.id)))
                .go();
          }
        }
      });

  /// ID plánů, jejichž trénink byl v daný den dokončen.
  Stream<Set<int>> watchFinishedPlanIds(DateTime day) =>
      (select(workoutSessions)
            ..where((s) =>
                s.planId.isNotNull() &
                s.endedAt.isNotNull() &
                s.startedAt.isBiggerOrEqualValue(startOfDay(day)) &
                s.startedAt.isSmallerThanValue(endOfDayExclusive(day))))
          .watch()
          .map((rows) => {for (final r in rows) r.planId!});

  // ---------------------------------------------------------------------
  // Plány
  // ---------------------------------------------------------------------

  Stream<List<WorkoutPlan>> watchPlans() =>
      (select(workoutPlans)..orderBy([(p) => OrderingTerm.asc(p.name)]))
          .watch();

  Stream<WorkoutPlan?> watchPlan(int id) =>
      (select(workoutPlans)..where((p) => p.id.equals(id))).watchSingleOrNull();

  Future<int> createPlan(String name) =>
      into(workoutPlans).insert(WorkoutPlansCompanion.insert(name: name));

  Future<void> renamePlan(int id, String name) =>
      (update(workoutPlans)..where((p) => p.id.equals(id)))
          .write(WorkoutPlansCompanion(name: Value(name)));

  Future<void> setPlanWeekdays(int id, int mask) =>
      (update(workoutPlans)..where((p) => p.id.equals(id)))
          .write(WorkoutPlansCompanion(weekdaysMask: Value(mask)));

  /// [minutes] = minuty od půlnoci, null = bez pevného času.
  Future<void> setPlanTime(int id, int? minutes) =>
      (update(workoutPlans)..where((p) => p.id.equals(id)))
          .write(WorkoutPlansCompanion(plannedTimeMinutes: Value(minutes)));

  Future<void> deletePlan(int id) =>
      (delete(workoutPlans)..where((p) => p.id.equals(id))).go();

  /// Cviky plánu i s jejich sériemi. Stream reaguje i na změny sérií.
  Stream<List<PlanItem>> watchPlanItems(int planId) {
    final trigger = customSelect(
      'SELECT COUNT(*) AS c FROM plan_sets',
      readsFrom: {planSets, planExercises, exercises},
    ).watch();
    return trigger.asyncMap((_) => getPlanItems(planId));
  }

  Future<List<PlanItem>> getPlanItems(int planId) async {
    final rows = await (select(planExercises).join([
      innerJoin(exercises, exercises.id.equalsExp(planExercises.exerciseId)),
    ])
          ..where(planExercises.planId.equals(planId))
          ..orderBy([
            OrderingTerm.asc(planExercises.position),
            OrderingTerm.asc(planExercises.id),
          ]))
        .get();
    final result = <PlanItem>[];
    for (final r in rows) {
      final item = r.readTable(planExercises);
      result.add((
        item: item,
        exercise: r.readTable(exercises),
        sets: await getPlanSets(item.id),
      ));
    }
    return result;
  }

  Future<List<PlanSet>> getPlanSets(int planExerciseId) => (select(planSets)
        ..where((s) => s.planExerciseId.equals(planExerciseId))
        ..orderBy([(s) => OrderingTerm.asc(s.position)]))
      .get();

  Future<void> addExerciseToPlan(int planId, int exerciseId) =>
      transaction(() async {
        // Za poslední položku (po smazání položek můžou v pořadí být
        // mezery, počet položek by mohl dát stejné pořadí dvakrát).
        final positions = await (select(planExercises)
              ..where((pe) => pe.planId.equals(planId)))
            .map((pe) => pe.position)
            .get();
        final next = positions.isEmpty
            ? 0
            : positions.reduce((a, b) => a > b ? a : b) + 1;
        final id = await into(planExercises).insert(
          PlanExercisesCompanion.insert(
            planId: planId,
            exerciseId: exerciseId,
            position: next,
          ),
        );
        await _insertPlanSets(id, defaultPlanSets);
      });

  /// Uloží série cviku v plánu (nahradí stávající) a pauzu mezi sériemi.
  Future<void> savePlanItem(
    int planExerciseId, {
    required List<PlanSetDraft> sets,
    required int restSeconds,
    bool restAuto = false,
    Value<String?> note = const Value.absent(),
  }) =>
      transaction(() async {
        await (delete(planSets)
              ..where((s) => s.planExerciseId.equals(planExerciseId)))
            .go();
        await _insertPlanSets(planExerciseId, sets);
        await (update(planExercises)
              ..where((pe) => pe.id.equals(planExerciseId)))
            .write(PlanExercisesCompanion(
          restSeconds: Value(restSeconds),
          restAuto: Value(restAuto),
          targetSets: Value(sets.length),
          note: note,
        ));
      });

  /// Moje poznámka ke cviku (prázdná = smazat).
  Future<void> setExerciseNote(int exerciseId, String? note) {
    final t = note?.trim() ?? '';
    return (update(exercises)..where((e) => e.id.equals(exerciseId)))
        .write(ExercisesCompanion(note: Value(t.isEmpty ? null : clipNote(t))));
  }

  Future<void> _insertPlanSets(
      int planExerciseId, List<PlanSetDraft> sets) async {
    for (var i = 0; i < sets.length; i++) {
      await into(planSets).insert(PlanSetsCompanion.insert(
        planExerciseId: planExerciseId,
        position: i,
        reps: sets[i].reps,
        weightKg: Value(sets[i].weightKg),
        isWarmup: Value(sets[i].isWarmup),
        isDrop: Value(sets[i].isDrop),
      ));
    }
  }

  Future<void> removePlanItem(int planExerciseId) => transaction(() async {
        final item = await (select(planExercises)
              ..where((pe) => pe.id.equals(planExerciseId)))
            .getSingleOrNull();
        await (delete(planExercises)
              ..where((pe) => pe.id.equals(planExerciseId)))
            .go();
        // Supersérie, ze které cvik zmizel, může zůstat s jedním cvikem.
        if (item != null) await _normalizePlanSupersets(item.planId);
      });

  /// Uloží nové pořadí cviků v plánu (ID v požadovaném pořadí).
  /// Supersérie, jejichž cviky už po přesunu nejdou po sobě, se rozpojí.
  Future<void> reorderPlanItems(List<int> planExerciseIdsInOrder) =>
      transaction(() async {
        for (var i = 0; i < planExerciseIdsInOrder.length; i++) {
          await (update(planExercises)
                ..where((pe) => pe.id.equals(planExerciseIdsInOrder[i])))
              .write(PlanExercisesCompanion(position: Value(i)));
        }
        if (planExerciseIdsInOrder.isNotEmpty) {
          final first = await (select(planExercises)
                ..where((pe) => pe.id.equals(planExerciseIdsInOrder.first)))
              .getSingleOrNull();
          if (first != null) await _normalizePlanSupersets(first.planId);
        }
      });

  /// Cviky plánu v pořadí (bez sérií).
  Future<List<PlanExercise>> _planExercisesInOrder(int planId) =>
      (select(planExercises)
            ..where((pe) => pe.planId.equals(planId))
            ..orderBy([
              (pe) => OrderingTerm.asc(pe.position),
              (pe) => OrderingTerm.asc(pe.id),
            ]))
          .get();

  /// Zapíše skupiny supersérií (ve stejném pořadí jako [items]), jen změny.
  Future<void> _writePlanSupersets(
    List<PlanExercise> items,
    List<int?> groups,
  ) async {
    for (var i = 0; i < items.length; i++) {
      if (items[i].supersetGroup != groups[i]) {
        await (update(planExercises)..where((pe) => pe.id.equals(items[i].id)))
            .write(PlanExercisesCompanion(supersetGroup: Value(groups[i])));
      }
    }
  }

  Future<void> _normalizePlanSupersets(int planId) async {
    final items = await _planExercisesInOrder(planId);
    await _writePlanSupersets(
      items,
      normalizeSupersetGroups([for (final it in items) it.supersetGroup]),
    );
  }

  /// Propojí cvik plánu s následujícím do supersérie.
  /// Vrací false, když to nejde (poslední cvik, víc než 3 cviky…).
  Future<bool> linkPlanItemWithNext(int planId, int planExerciseId) =>
      transaction(() async {
        final items = await _planExercisesInOrder(planId);
        final index = items.indexWhere((it) => it.id == planExerciseId);
        if (index < 0) return false;
        final groups = linkSupersetWithNext(
          [for (final it in items) it.supersetGroup],
          index,
        );
        if (groups == null) return false;
        await _writePlanSupersets(items, groups);
        return true;
      });

  /// Vyjme cvik plánu ze supersérie.
  Future<void> unlinkPlanItem(int planId, int planExerciseId) =>
      transaction(() async {
        final items = await _planExercisesInOrder(planId);
        final index = items.indexWhere((it) => it.id == planExerciseId);
        if (index < 0) return;
        await _writePlanSupersets(
          items,
          unlinkSuperset([for (final it in items) it.supersetGroup], index),
        );
      });

  // ---------------------------------------------------------------------
  // Tréninky a série
  // ---------------------------------------------------------------------

  /// Rozpracovaný (neukončený) trénink, nebo null.
  Stream<WorkoutSession?> watchActiveSession() => (select(workoutSessions)
        ..where((s) => s.endedAt.isNull())
        ..orderBy([(s) => OrderingTerm.desc(s.startedAt)])
        ..limit(1))
      .watchSingleOrNull();

  Future<WorkoutSession?> getActiveSession() => (select(workoutSessions)
        ..where((s) => s.endedAt.isNull())
        ..orderBy([(s) => OrderingTerm.desc(s.startedAt)])
        ..limit(1))
      .getSingleOrNull();

  Future<WorkoutSession> getSession(int id) =>
      (select(workoutSessions)..where((s) => s.id.equals(id))).getSingle();

  Future<int> startSession({
    int? planId,
    SessionKind kind = SessionKind.full,
    DateTime? startedAt,
    TrainingFocus? focus,
    bool light = false,
  }) =>
      into(workoutSessions).insert(
        WorkoutSessionsCompanion.insert(
          startedAt: startedAt ?? DateTime.now(),
          planId: Value(planId),
          kind: Value(kind),
          focus: Value(focus),
          light: Value(light),
        ),
      );

  /// Zaměření nového tréninku: zaměření plánu, jinak cíl z profilu.
  Future<TrainingFocus> focusForNewSession(int? planId) async {
    if (planId != null) {
      final plan = await (select(workoutPlans)
            ..where((p) => p.id.equals(planId)))
          .getSingleOrNull();
      final focus = plan?.focus;
      if (focus != null) return focus;
    }
    final profile = await (select(userProfiles)..limit(1)).getSingleOrNull();
    final value = profile?.trainingFocus;
    return value != null && value >= 0 && value < TrainingFocus.values.length
        ? TrainingFocus.values[value]
        : TrainingFocus.muscle;
  }

  /// Změna zaměření jednoho tréninku (síla / svaly / výdrž). Cíl v profilu
  /// ani zaměření plánu se nemění.
  Future<void> setSessionFocus(int sessionId, TrainingFocus focus) =>
      (update(workoutSessions)..where((s) => s.id.equals(sessionId)))
          .write(WorkoutSessionsCompanion(focus: Value(focus)));

  /// Cíl tréninku v profilu (výchozí zaměření tréninků).
  Future<void> setTrainingGoal(TrainingFocus goal) =>
      updateProfile(UserProfilesCompanion(trainingFocus: Value(goal.index)));

  /// Úroveň pokročilosti v profilu. Tréninky pro návrh další úrovně se
  /// počítají od teď; odmítnutý návrh se zapomene.
  Future<void> setExperienceLevel(ExperienceLevel level, {DateTime? now}) =>
      updateProfile(UserProfilesCompanion(
        experienceLevel: Value(level.index),
        experienceSince: Value(now ?? DateTime.now()),
        experiencePromptAt: const Value(null),
      ));

  /// Kolikrát týdně a jak dlouho chce trénovat (doporučení programů).
  Future<void> setTrainingSchedule(
          {required int daysPerWeek, required int minutes}) =>
      updateProfile(UserProfilesCompanion(
        trainingDaysPerWeek: Value(daysPerWeek),
        sessionMinutes: Value(minutes),
      ));

  /// Návrh změny úrovně odmítnut („Teď ne“) – další nejdřív za 30 dní.
  Future<void> dismissExperiencePrompt({DateTime? now}) => updateProfile(
      UserProfilesCompanion(experiencePromptAt: Value(now ?? DateTime.now())));

  Future<void> finishSession(
    int id, {
    double? estimatedKcal,
    DateTime? endedAt,
  }) =>
      (update(workoutSessions)..where((s) => s.id.equals(id))).write(
        WorkoutSessionsCompanion(
          endedAt: Value(endedAt ?? DateTime.now()),
          estimatedKcal: Value(estimatedKcal),
        ),
      );

  /// Odebere cvik z rozpracovaného tréninku: smaže jeho zapsané série
  /// ([setIds]) a zapamatuje si ho, aby se cvik z plánu po návratu do
  /// tréninku znovu nenačetl (WorkoutSessions.skippedBlocks).
  Future<void> removeSessionBlock(
    int sessionId, {
    required int exerciseId,
    required int slot,
    required List<int> setIds,
  }) =>
      transaction(() async {
        if (setIds.isNotEmpty) {
          await (delete(setEntries)..where((s) => s.id.isIn(setIds))).go();
        }
        final session = await getSession(sessionId);
        final skipped = {
          ...?session.skippedBlocks?.split(',').where((e) => e.isNotEmpty),
          '$exerciseId:$slot',
        };
        await (update(workoutSessions)..where((s) => s.id.equals(sessionId)))
            .write(WorkoutSessionsCompanion(
                skippedBlocks: Value(skipped.join(','))));
      });

  /// Zahodí trénink včetně zapsaných sérií.
  Future<void> discardSession(int id) =>
      (delete(workoutSessions)..where((s) => s.id.equals(id))).go();

  Future<List<SetEntry>> getSessionSets(int sessionId) => (select(setEntries)
        ..where((e) => e.sessionId.equals(sessionId))
        ..orderBy([
          (e) => OrderingTerm.asc(e.exerciseId),
          (e) => OrderingTerm.asc(e.position),
        ]))
      .get();

  Future<int> insertSet({
    required int sessionId,
    required int exerciseId,
    required int position,
    double? weightKg,
    int? reps,
    int? durationSeconds,
    bool isWarmup = false,
    bool isDrop = false,
    int? supersetGroup,
  }) =>
      into(setEntries).insert(SetEntriesCompanion.insert(
        sessionId: sessionId,
        exerciseId: exerciseId,
        position: position,
        weightKg: Value(weightKg),
        reps: Value(reps),
        durationSeconds: Value(durationSeconds),
        isWarmup: Value(isWarmup),
        isDrop: Value(isDrop),
        supersetGroup: Value(supersetGroup),
      ));

  Future<void> updateSet(
    int id, {
    double? weightKg,
    int? reps,
    int? durationSeconds,
  }) =>
      (update(setEntries)..where((e) => e.id.equals(id))).write(
        SetEntriesCompanion(
          weightKg: Value(weightKg),
          reps: Value(reps),
          durationSeconds: Value(durationSeconds),
        ),
      );

  Future<void> deleteSet(int id) =>
      (delete(setEntries)..where((e) => e.id.equals(id))).go();

  /// Nové pořadí uložené série (po vložení drop série doprostřed cviku).
  Future<void> updateSetPosition(int id, int position) =>
      (update(setEntries)..where((e) => e.id.equals(id)))
          .write(SetEntriesCompanion(position: Value(position)));

  /// Supersérie cviku v tréninku: zapíše skupinu ke všem jeho sériím
  /// (po propojení / rozpojení cviků během tréninku).
  Future<void> setSessionSupersetGroup(
    int sessionId,
    int exerciseId,
    int? group,
  ) =>
      (update(setEntries)
            ..where((e) =>
                e.sessionId.equals(sessionId) &
                e.exerciseId.equals(exerciseId)))
          .write(SetEntriesCompanion(supersetGroup: Value(group)));

  /// Pocit po tréninku ze souhrnu (null = nevyplněno).
  Future<void> setSessionFeeling(int sessionId, WorkoutFeeling? feeling) =>
      (update(workoutSessions)..where((s) => s.id.equals(sessionId)))
          .write(WorkoutSessionsCompanion(feeling: Value(feeling)));

  /// Série daného cviku z posledního dokončeného tréninku (pro předvyplnění).
  Future<List<SetEntry>> previousSetsFor(
    int exerciseId, {
    int? excludeSessionId,
  }) async {
    Expression<bool> cond = setEntries.exerciseId.equals(exerciseId) &
        workoutSessions.endedAt.isNotNull();
    if (excludeSessionId != null) {
      cond = cond & workoutSessions.id.equals(excludeSessionId).not();
    }
    final last = await (select(setEntries).join([
      innerJoin(
        workoutSessions,
        workoutSessions.id.equalsExp(setEntries.sessionId),
      ),
    ])
          ..where(cond)
          ..orderBy([OrderingTerm.desc(workoutSessions.startedAt)])
          ..limit(1))
        .getSingleOrNull();
    if (last == null) return [];
    final sessionId = last.readTable(setEntries).sessionId;
    return (select(setEntries)
          ..where((e) =>
              e.sessionId.equals(sessionId) & e.exerciseId.equals(exerciseId))
          ..orderBy([(e) => OrderingTerm.asc(e.position)]))
        .get();
  }

  /// Osobní rekord cviku (nejtěžší série) ze všech dokončených
  /// tréninků kromě [excludeSessionId]. Rozcvičkové ani drop série se
  /// nepočítají.
  /// Null, pokud cvik ještě nebyl zapsán s vahou.
  Future<ExerciseRecord?> exerciseRecord(
    int exerciseId, {
    int? excludeSessionId,
  }) async {
    Expression<bool> cond = setEntries.exerciseId.equals(exerciseId) &
        setEntries.isWarmup.equals(false) &
        setEntries.isDrop.equals(false) &
        setEntries.weightKg.isNotNull() &
        setEntries.reps.isNotNull() &
        workoutSessions.endedAt.isNotNull();
    if (excludeSessionId != null) {
      cond = cond & workoutSessions.id.equals(excludeSessionId).not();
    }
    final rows = await (select(setEntries).join([
      innerJoin(
        workoutSessions,
        workoutSessions.id.equalsExp(setEntries.sessionId),
      ),
    ])
          ..where(cond))
        .get();
    ExerciseRecord? best;
    for (final r in rows) {
      final s = r.readTable(setEntries);
      final value = recordValue(s.weightKg, s.reps);
      if (value != null && (best == null || value > best.value)) {
        best = (
          value: value,
          weightKg: s.weightKg!,
          reps: s.reps!,
          date: r.readTable(workoutSessions).startedAt,
        );
      }
    }
    return best;
  }

  Future<List<Exercise>> getExercisesByIds(Iterable<int> ids) =>
      (select(exercises)..where((e) => e.id.isIn(ids))).get();

  // ---------------------------------------------------------------------
  // Historie
  // ---------------------------------------------------------------------

  Stream<List<SessionSummary>> watchSessionHistory({int limit = 100}) {
    return customSelect(
      'SELECT s.id, s.started_at, s.ended_at, s.kind, p.name AS plan_name, '
      'COUNT(e.id) AS set_count, '
      'COALESCE(SUM(e.weight_kg * e.reps), 0.0) AS volume '
      'FROM workout_sessions s '
      'LEFT JOIN workout_plans p ON p.id = s.plan_id '
      'LEFT JOIN set_entries e ON e.session_id = s.id AND e.is_warmup = 0 '
      'WHERE s.ended_at IS NOT NULL '
      'GROUP BY s.id '
      'ORDER BY s.started_at DESC '
      'LIMIT ?',
      variables: [Variable.withInt(limit)],
      readsFrom: {workoutSessions, workoutPlans, setEntries},
    ).watch().map((rows) => [
          for (final r in rows)
            (
              id: r.read<int>('id'),
              startedAt: r.read<DateTime>('started_at'),
              endedAt: r.readNullable<DateTime>('ended_at'),
              kind: SessionKind.values[r.read<int>('kind')],
              planName: r.readNullable<String>('plan_name'),
              setCount: r.read<int>('set_count'),
              volumeKg: r.read<double>('volume'),
            ),
        ]);
  }

  // ---------------------------------------------------------------------
  // Hotové programy
  // ---------------------------------------------------------------------

  /// Vytvoří plány uživatele z hotového programu. [languageCode] určuje
  /// jazyk názvů plánů.
  /// [weekdayMasks] (volitelně) přepíše dny jednotlivých plánů programu
  /// ve stejném pořadí, jak je má program.
  /// Přidá hotový program jako běžné plány. [goal] = cíl (síla / svaly /
  /// výdrž), podle něj se nastaví série, opakování a rozsah opakování;
  /// program s pevným cílem ho ignoruje. Plány dostanou zaměření podle
  /// cíle (pauzy a progrese tréninků podle nich). [level] = úroveň
  /// uživatele – podle ní se upraví počet sérií (null = jak je v programu).
  /// [maxMinutes] = délka tréninku z profilu – delší tréninky se zkrátí
  /// (data/seed/program_fit.dart).
  Future<void> addProgram(
    TemplateProgram program, {
    required String languageCode,
    List<int>? weekdayMasks,
    TrainingFocus goal = TrainingFocus.muscle,
    ExperienceLevel? level,
    int? maxMinutes,
  }) =>
      transaction(() async {
        final bySlug = {
          for (final e in await (select(exercises)
                ..where((e) => e.slug.isNotNull()))
              .get())
            e.slug!: e,
        };
        final focus = programGoal(program, goal);
        for (final (index, plan) in program.plans.indexed) {
          final mask = (weekdayMasks != null && index < weekdayMasks.length)
              ? weekdayMasks[index]
              : plan.weekdaysMask;
          final planId = await into(workoutPlans).insert(
            WorkoutPlansCompanion.insert(
              name: seedText(
                languageCode,
                en: plan.nameEn,
                cs: plan.nameCs,
                other: (t) => t.planNames[plan.nameEn],
              ),
              weekdaysMask: Value(mask),
              focus: Value(focus),
            ),
          );
          var planned =
              plannedItems(plan, goal, program: program, level: level);
          if (maxMinutes != null) {
            planned = fitToMinutes(planned, focus, maxMinutes);
          }
          var position = 0;
          for (final (:item, :sets) in planned) {
            final exercise = bySlug[item.slug];
            if (exercise == null) continue;
            final range = templateRangeFor(item, focus, program: program);
            final peId = await into(planExercises).insert(
              PlanExercisesCompanion.insert(
                planId: planId,
                exerciseId: exercise.id,
                position: position++,
                targetSets: Value(sets.length),
                supersetGroup: Value(item.superset),
                repRangeMin: Value(range?.min),
                repRangeMax: Value(range?.max),
              ),
            );
            await _insertPlanSets(peId, sets);
          }
        }
      });

  /// Zaměření plánu (null = cíl z profilu).
  Future<void> setPlanFocus(int id, TrainingFocus? focus) =>
      (update(workoutPlans)..where((p) => p.id.equals(id)))
          .write(WorkoutPlansCompanion(focus: Value(focus)));

  // ---------------------------------------------------------------------
  // Plán B – domácí rutiny
  // ---------------------------------------------------------------------

  Future<List<HomeRoutineWithExercises>> getHomeRoutines() async {
    final routines = await select(homeRoutines).get();
    final result = <HomeRoutineWithExercises>[];
    for (final r in routines) {
      final rows = await (select(homeRoutineExercises).join([
        innerJoin(
          exercises,
          exercises.id.equalsExp(homeRoutineExercises.exerciseId),
        ),
      ])
            ..where(homeRoutineExercises.routineId.equals(r.id))
            ..orderBy([OrderingTerm.asc(homeRoutineExercises.position)]))
          .get();
      result.add((
        routine: r,
        items: [
          for (final row in rows)
            (
              exercise: row.readTable(exercises),
              workSeconds: row.readTable(homeRoutineExercises).workSeconds,
              restSeconds: row.readTable(homeRoutineExercises).restSeconds,
            ),
        ],
      ));
    }
    return result;
  }

  /// Uloží dokončenou domácí rutinu jako trénink typu plán B.
  Future<void> savePlanBSession({
    required DateTime startedAt,
    required List<({int exerciseId, int seconds})> done,
    double? estimatedKcal,
  }) =>
      transaction(() async {
        final id = await startSession(
          kind: SessionKind.planB,
          startedAt: startedAt,
        );
        for (var i = 0; i < done.length; i++) {
          await insertSet(
            sessionId: id,
            exerciseId: done[i].exerciseId,
            position: i,
            durationSeconds: done[i].seconds,
          );
        }
        await finishSession(id, estimatedKcal: estimatedKcal);
      });

  /// Průměr MET hodnot cviků (pro odhad kalorií plánu B).
  Future<double> averageMet(Iterable<int> exerciseIds) async {
    final list = await getExercisesByIds(exerciseIds);
    if (list.isEmpty) return 5;
    return list.map((e) => e.met).reduce((a, b) => a + b) / list.length;
  }

  // ---------------------------------------------------------------------
  // Plánované tréninky na další dny (notifikace, kalendář)
  // ---------------------------------------------------------------------

  /// Tréninky naplánované na [days] dní od [from]: podle dnů v týdnu
  /// plus odložené, minus odložené jinam a vynechané.
  Future<List<PlannedWorkout>> plannedWorkouts(DateTime from, int days) async {
    final start = startOfDay(from);
    final end = DateTime(start.year, start.month, start.day + days);
    final plans = await select(workoutPlans).get();
    final scheduled = await (select(scheduledWorkouts)
          ..where((s) =>
              s.scheduledAt.isBiggerOrEqualValue(start) &
              s.scheduledAt.isSmallerThanValue(end)))
        .get();
    final result = <PlannedWorkout>[];
    for (var d = 0; d < days; d++) {
      final day = DateTime(start.year, start.month, start.day + d);
      final dayIndex = day.weekday - 1;
      final forDay = scheduled.where((s) => startOfDay(s.scheduledAt) == day);
      final added = <int, ScheduledWorkout>{
        for (final s in forDay)
          if (s.status.addsPlan) s.planId: s,
      };
      final removed = {
        for (final s in forDay)
          if (s.status.removesPlan) s.planId,
      };
      for (final p in plans) {
        final byWeekday = p.weekdaysMask & (1 << dayIndex) != 0;
        final extra = added[p.id];
        if ((byWeekday || extra != null) && !removed.contains(p.id)) {
          result.add((
            day: day,
            plan: p,
            minutes: scheduledMinutesOf(extra) ?? p.plannedTimeMinutes,
            scheduleId: extra?.id,
          ));
        }
      }
    }
    return result;
  }

  /// Tréninky naplánované v kalendáři od [from] na [days] dní – mění se
  /// s plány i se záznamy kalendáře (obrazovka Kalendář).
  Stream<List<PlannedWorkout>> watchPlannedWorkouts(DateTime from, int days) {
    // Prázdný dotaz, který se ozve při každé změně plánů nebo kalendáře.
    return customSelect('SELECT 1',
            readsFrom: {scheduledWorkouts, workoutPlans})
        .watch()
        .asyncMap((_) => plannedWorkouts(from, days));
  }

  /// Přidá trénink plánu do kalendáře na den [day], volitelně v čas
  /// [minutes] (minuty od půlnoci). Vrací ID záznamu.
  Future<int> addPlanToDay(int planId, DateTime day, {int? minutes}) {
    final d = startOfDay(day);
    return into(scheduledWorkouts).insert(ScheduledWorkoutsCompanion.insert(
      planId: planId,
      scheduledAt: minutes == null
          ? d
          : DateTime(d.year, d.month, d.day, minutes ~/ 60, minutes % 60),
      status: const Value(ScheduleStatus.added),
    ));
  }

  /// Odebere trénink přidaný do kalendáře (nebo odložený) – záznam [id].
  Future<void> removeScheduled(int id) =>
      (delete(scheduledWorkouts)..where((s) => s.id.equals(id))).go();

  Stream<bool> watchWorkoutDoneOn(DateTime day) => (select(workoutSessions)
        ..where((s) =>
            s.endedAt.isNotNull() &
            s.startedAt.isBiggerOrEqualValue(startOfDay(day)) &
            s.startedAt.isSmallerThanValue(endOfDayExclusive(day)))
        ..limit(1))
      .watch()
      .map((rows) => rows.isNotEmpty);

  // ---------------------------------------------------------------------
  // Odkazy na události v kalendáři telefonu
  // ---------------------------------------------------------------------

  Future<List<CalendarLink>> calendarLinksFrom(DateTime day) =>
      (select(calendarLinks)
            ..where((c) => c.day.isBiggerOrEqualValue(startOfDay(day))))
          .get();

  Future<void> addCalendarLink(String eventId, int planId, DateTime day) =>
      into(calendarLinks).insert(CalendarLinksCompanion.insert(
        eventId: eventId,
        planId: Value(planId),
        day: startOfDay(day),
      ));

  Future<void> deleteCalendarLink(int id) =>
      (delete(calendarLinks)..where((c) => c.id.equals(id))).go();

  Future<List<CoachCalendarEvent>> allCoachCalendarEvents() =>
      select(coachCalendarEvents).get();

  Future<void> addCoachCalendarEvent(
    String sessionKey,
    String eventId,
    int version, {
    DateTime? startAt,
  }) =>
      into(coachCalendarEvents).insert(CoachCalendarEventsCompanion.insert(
        sessionKey: sessionKey,
        eventId: eventId,
        version: Value(version),
        startAt: Value(startAt),
      ));

  Future<void> deleteCoachCalendarEvents(String sessionKey) =>
      (delete(coachCalendarEvents)
            ..where((e) => e.sessionKey.equals(sessionKey)))
          .go();

  // ---------------------------------------------------------------------
  // Data pro grafy
  // ---------------------------------------------------------------------

  Stream<List<BodyWeightEntry>> watchWeightsSince(DateTime from) =>
      (select(bodyWeightEntries)
            ..where((b) => b.day.isBiggerOrEqualValue(startOfDay(from)))
            ..orderBy([(b) => OrderingTerm.asc(b.day)]))
          .watch();

  /// Cviky, které mají alespoň jednu dokončenou sérii s vahou.
  Stream<List<Exercise>> watchExercisesWithHistory() {
    final query = select(exercises).join([
      innerJoin(setEntries, setEntries.exerciseId.equalsExp(exercises.id)),
      innerJoin(
        workoutSessions,
        workoutSessions.id.equalsExp(setEntries.sessionId),
      ),
    ])
      ..where(setEntries.weightKg.isNotNull() &
          setEntries.reps.isNotNull() &
          workoutSessions.endedAt.isNotNull())
      ..groupBy([exercises.id]);
    return query.watch().map((rows) => [
          for (final r in rows) r.readTable(exercises),
        ]);
  }

  /// Nejtěžší série cviku ([recordValue]) v každém dokončeném tréninku.
  Stream<List<SeriesPoint>> watchTopWeightSeries(int exerciseId) {
    final query = select(setEntries).join([
      innerJoin(
        workoutSessions,
        workoutSessions.id.equalsExp(setEntries.sessionId),
      ),
    ])
      ..where(setEntries.exerciseId.equals(exerciseId) &
          setEntries.isWarmup.equals(false) &
          setEntries.isDrop.equals(false) &
          setEntries.weightKg.isNotNull() &
          setEntries.reps.isNotNull() &
          workoutSessions.endedAt.isNotNull())
      ..orderBy([OrderingTerm.asc(workoutSessions.startedAt)]);
    return query.watch().map((rows) {
      final bestBySession = <int, SeriesPoint>{};
      for (final r in rows) {
        final s = r.readTable(setEntries);
        final value = recordValue(s.weightKg, s.reps);
        if (value == null) continue;
        final current = bestBySession[s.sessionId];
        if (current == null || value > current.y) {
          bestBySession[s.sessionId] =
              (x: r.readTable(workoutSessions).startedAt, y: value);
        }
      }
      return bestBySession.values.toList()..sort((a, b) => a.x.compareTo(b.x));
    });
  }

  /// Začátky dokončených tréninků od data (pro graf frekvence).
  Stream<List<DateTime>> watchWorkoutDatesSince(DateTime from) =>
      (select(workoutSessions)
            ..where((s) =>
                s.endedAt.isNotNull() &
                s.startedAt.isBiggerOrEqualValue(startOfDay(from))))
          .watch()
          .map((rows) => [for (final r in rows) r.startedAt]);

  /// Začátky dokončených plnohodnotných tréninků (bez 5minutových rutin
  /// Plán B) od [from] – pro vývoj úrovně (core/experience_level.dart).
  Stream<List<DateTime>> watchFullWorkoutDatesSince(DateTime from) =>
      (select(workoutSessions)
            ..where((s) =>
                s.endedAt.isNotNull() &
                s.kind.equalsValue(SessionKind.full) &
                s.startedAt.isBiggerOrEqualValue(startOfDay(from))))
          .watch()
          .map((rows) => [for (final r in rows) r.startedAt]);

  // ---------------------------------------------------------------------
  // Smazání všech dat
  // ---------------------------------------------------------------------

  /// Smaže všechna data uživatele a vrátí profil do výchozího stavu.
  /// Knihovna vestavěných cviků a domácí rutiny zůstávají.
  Future<void> deleteAllUserData() => transaction(() async {
        // Předplatné a dárek Premium patří k uživateli, ne k datům –
        // smazání dat je nesmí zrušit (po spuštění plateb by o ně přišel).
        final previous = await (select(userProfiles)
              ..where((u) => u.id.equals(_profileId)))
            .getSingleOrNull();
        await delete(setEntries).go();
        await delete(workoutSessions).go();
        await delete(scheduledWorkouts).go();
        await delete(progressionEvents).go();
        await delete(planSets).go();
        await delete(planExercises).go();
        await delete(workoutPlans).go();
        await delete(waterEntries).go();
        await delete(bodyWeightEntries).go();
        await delete(recoveryDays).go();
        await delete(periods).go();
        await delete(calendarLinks).go();
        await delete(challenges).go();
        await delete(achievements).go();
        await (delete(exercises)..where((e) => e.isCustom.equals(true))).go();
        await delete(userProfiles).go();
        await into(userProfiles).insert(UserProfilesCompanion(
          id: const Value(_profileId),
          isPremium: Value(previous?.isPremium ?? false),
          premiumGiftUntil: Value(previous?.premiumGiftUntil),
          premiumEarlyAt: Value(previous?.premiumEarlyAt),
        ));
      });
}
