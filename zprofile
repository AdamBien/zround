#!/usr/bin/env -S java --source 25
import module jdk.jfr;

String name = MethodHandles.lookup().lookupClass().getName();
String version = "2026-12-31.1";

static final String CLASSPATH = "--cp";
static final String SECONDS = "--seconds";
static final String RECORDING = "--recording";
static final String BENCHMARK = "--benchmark";
static final Set<String> OPTIONS = Set.of(CLASSPATH, SECONDS, RECORDING, BENCHMARK);
static final String JFR = ".jfr";

/// Copied from zcl, https://github.com/AdamBien/zcl — zero-dependency colour logger by Adam Bien, trimmed to the levels this script uses.
enum Log {

    ERROR("\033[38;2;220;50;47m", System.err),
    INFO("\033[38;2;133;153;0m", System.out),
    SYSTEM("\033[38;2;38;139;210m", System.out),
    WARNING("\033[38;2;181;137;0m", System.out);

    static final String RESET = "\u001B[0m";
    String color;
    PrintStream out;

    Log(String color, PrintStream out) {
        this.color = color;
        this.out = out;
    }

    void out(String message) {
        this.out.println(this.color + message + RESET);
    }
}

/// Which frames count: those of the classes of the project and, for a recorded workload, only below the measured work.
record Subject(Set<String> classes, Optional<String> benchmark) {

    static final String GENERATED = "$$";
    static final String CLASS = ".class";
    static final String MEASURED_WORK = "rate";

    static Subject of(Path classpath, Optional<String> benchmark) throws IOException {
        if (Files.isDirectory(classpath)) {
            return new Subject(classesIn(classpath), benchmark);
        }
        try (var jar = FileSystems.newFileSystem(classpath)) {
            return new Subject(classesIn(jar.getPath("/")), benchmark);
        }
    }

    static Set<String> classesIn(Path root) throws IOException {
        try (var files = Files.walk(root)) {
            return files.map(file -> root.relativize(file).toString()).filter(file -> file.endsWith(CLASS))
                    .map(file -> file.substring(0, file.length() - CLASS.length()).replace('/', '.').replace('\\', '.'))
                    .collect(Collectors.toSet());
        }
    }

    /// The classes that the JVM generates for lambdas only pass the call on.
    boolean isOfProject(RecordedMethod method) {
        var type = method.getType().getName();
        return this.classes.contains(type) && !type.contains(GENERATED);
    }

    /// A benchmark also prepares its data. When its measured work runs in a method named `rate`, only that counts.
    boolean isMeasured(RecordedStackTrace trace) {
        return this.benchmark.isEmpty() || trace.getFrames().stream().map(RecordedFrame::getMethod)
                .anyMatch(method -> method.getName().equals(MEASURED_WORK) && isOfBenchmark(method.getType().getName()));
    }

    boolean isOfBenchmark(String type) {
        return type.equals(this.benchmark.get()) || type.startsWith(this.benchmark.get() + "$");
    }
}

/// What one sample saw of the project: the method that did the work or called the JDK for it, and every method on the way there.
/// The path is a set, so a recursive method counts once per sample.
record Sighting(String method, Set<String> path, long weight) {

    static final Pattern LAMBDA = Pattern.compile("lambda\\$(\\w+)\\$\\d+");

    /// Empty when the sample saw nothing of the subject.
    static Optional<Sighting> of(RecordedEvent event, long weight, Subject subject) {
        var trace = event.getStackTrace();
        if (trace == null || !subject.isMeasured(trace)) {
            return Optional.empty();
        }
        var methods = trace.getFrames().stream().map(RecordedFrame::getMethod).filter(subject::isOfProject).map(Sighting::named).toList();
        return methods.isEmpty() ? Optional.empty() : Optional.of(new Sighting(methods.getFirst(), Set.copyOf(methods), weight));
    }

    /// The body of a lambda counts for the method that contains it.
    static String named(RecordedMethod method) {
        var type = method.getType().getName();
        return type.substring(type.lastIndexOf('.') + 1) + "." + LAMBDA.matcher(method.getName()).replaceAll("$1");
    }
}

/// The share of each method in everything seen, in percent. What ran outside the project is not part of the whole.
/// The own shares add up to 100, the shares with calls overlap.
record Shares(int samples, Map<String, Double> own, Map<String, Double> withCalls) {

    static Shares of(List<Sighting> sightings) {
        var total = sightings.stream().mapToLong(Sighting::weight).sum();
        var own = new HashMap<String, Double>();
        var withCalls = new HashMap<String, Double>();
        for (var sighting : sightings) {
            var share = 100.0 * sighting.weight() / total;
            own.merge(sighting.method(), share, Double::sum);
            sighting.path().forEach(method -> withCalls.merge(method, share, Double::sum));
        }
        return new Shares(sightings.size(), own, withCalls);
    }

    double own(String method) {
        return this.own.getOrDefault(method, 0.0);
    }

    double withCalls(String method) {
        return this.withCalls.getOrDefault(method, 0.0);
    }
}

/// Where a workload spends its time and its allocations. JFR takes the time samples only from threads that run Java code,
/// so waiting and native calls, such as writing to disk, are missing.
record Profile(Shares time, Shares allocation) {

    static final String TABLE = "%-44s %9s %11s %11s";
    static final int SHOWN = 15;
    /// Below this, a share of a few percent rests on a handful of samples.
    static final int FEW_SAMPLES = 200;
    static final double SMALLEST_SHARE = 1;
    /// A method with nearly the whole time below it and none of its own only passes the call on.
    static final double PASSES_ON = 95;

    /// Each time sample counts the same; an allocation sample counts with the bytes it stands for.
    static Profile of(Path recording, Subject subject) throws IOException {
        var time = new ArrayList<Sighting>();
        var allocation = new ArrayList<Sighting>();
        try (var file = new RecordingFile(recording)) {
            while (file.hasMoreEvents()) {
                var event = file.readEvent();
                switch (event.getEventType().getName()) {
                    case "jdk.ExecutionSample" -> Sighting.of(event, 1, subject).ifPresent(time::add);
                    case "jdk.ObjectAllocationSample" ->
                        Sighting.of(event, event.getLong("weight"), subject).ifPresent(allocation::add);
                    default -> {
                    }
                }
            }
        }
        return new Profile(Shares.of(time), Shares.of(allocation));
    }

    boolean matters(String method) {
        var works = this.time.own(method) >= SMALLEST_SHARE || this.allocation.own(method) >= SMALLEST_SHARE;
        return works || this.time.withCalls(method) >= SMALLEST_SHARE && this.time.withCalls(method) < PASSES_ON;
    }

    List<String> lines() {
        var methods = Stream.concat(this.time.withCalls().keySet().stream(), this.allocation.own().keySet().stream()).distinct()
                .filter(this::matters)
                .sorted(Comparator.<String>comparingDouble(this.time::own).thenComparingDouble(this.time::withCalls).reversed())
                .limit(SHOWN)
                .map(method -> TABLE.formatted(method, percent(this.time.own(method)), percent(this.time.withCalls(method)),
                        percent(this.allocation.own(method))));
        return Stream.concat(Stream.of(TABLE.formatted("method", "own time", "with calls", "allocation")), methods).toList();
    }

    static String percent(double share) {
        return "%.0f%%".formatted(share);
    }
}

record Arguments(String subject, Map<String, String> options) {

    static Arguments of(List<String> arguments) {
        var options = new HashMap<String, String>();
        var subjects = new ArrayList<String>();
        for (var index = 0; index < arguments.size(); index++) {
            var argument = arguments.get(index);
            if (!OPTIONS.contains(argument)) {
                subjects.add(argument);
                continue;
            }
            if (++index == arguments.size()) {
                throw new IllegalArgumentException(argument + " needs a value");
            }
            options.put(argument, arguments.get(index));
        }
        if (subjects.size() != 1 || subjects.getFirst().startsWith("-")) {
            throw new IllegalArgumentException("one workload or one recording is needed, see -help");
        }
        return new Arguments(subjects.getFirst(), options);
    }

    boolean isRecording() {
        return this.subject.endsWith(JFR);
    }

    Path classpath() throws IOException {
        var settings = zb();
        var jar = settings.getProperty("jar.dir", "zbo/") + "/" + settings.getProperty("jar.file.name", "app.jar");
        var classpath = Path.of(this.options.getOrDefault(CLASSPATH, jar));
        if (!Files.exists(classpath)) {
            throw new IllegalArgumentException("nothing at %s, build the project or name its classes with %s".formatted(classpath, CLASSPATH));
        }
        return classpath;
    }

    Path script() throws IOException {
        return this.options.containsKey(BENCHMARK) ? Path.of(this.options.get(BENCHMARK)) : benchmark();
    }

    Path recording() {
        var slug = this.subject.toLowerCase(Locale.ROOT).replaceAll("[^a-z0-9]+", "-");
        return Path.of(this.options.getOrDefault(RECORDING, "target/profiles/" + slug + JFR));
    }
}

/// The benchmark of the project: the only file in its folder whose name ends with Bench.
static Path benchmark() throws IOException {
    try (var files = Files.list(Path.of(""))) {
        var found = files.filter(Files::isRegularFile).filter(file -> file.toString().endsWith("Bench")).sorted().toList();
        if (found.size() != 1) {
            throw new IllegalStateException("the folder of the project needs one benchmark, a script with a name that ends with Bench, but has "
                    + (found.isEmpty() ? "none" : found.stream().map(Path::toString).collect(Collectors.joining(", "))));
        }
        return found.getFirst();
    }
}

/// The settings of zb, empty for a project that is built otherwise.
static Properties zb() throws IOException {
    var settings = new Properties();
    if (Files.exists(Path.of(".zb"))) {
        try (var file = Files.newBufferedReader(Path.of(".zb"))) {
            settings.load(file);
        }
    }
    return settings;
}

/// Runs the workload in a process of its own, so the recording holds nothing of this script.
/// The stack depth is above the default of 64, because a cut stack loses the frame of the benchmark, and the sample with it.
static void runWorkload(Arguments arguments) throws IOException, InterruptedException {
    var recording = arguments.recording();
    Files.createDirectories(recording.toAbsolutePath().getParent());
    if (!arguments.options().containsKey(RECORDING)) {
        // Not every project ignores the folder.
        Files.writeString(recording.resolveSibling(".gitignore"), "*\n");
    }
    var process = new ProcessBuilder("java", "-XX:FlightRecorderOptions=stackdepth=256",
            "-XX:StartFlightRecording=settings=profile,filename=" + recording, "--source", "25", "-cp", arguments.classpath().toString(), arguments.script().toString(),
            "--only", arguments.subject(), SECONDS, arguments.options().getOrDefault(SECONDS, "10"))
            .redirectErrorStream(true).start();
    var output = new String(process.getInputStream().readAllBytes()).strip();
    if (process.waitFor() != 0) {
        throw new IllegalArgumentException("the workload did not run:\n" + output);
    }
    IO.println(output.lines().toList().getLast());
}

String usage() {
    return """
            Usage: %1$s <workload> [options]
                   %1$s <recording.jfr> [--cp <path>]
              --cp <path>         The jar or the classes of the project, by default the jar that .zb names
              --benchmark <file>  The benchmark to run, by default the file in this folder whose name ends with Bench
              --seconds <n>       How long the workload repeats, 10 by default
              --recording <file>  Where to keep the recording, target/profiles/<workload>.jfr by default
              -help               Show this help
              -version            Show version
            Records a workload of the benchmark with JFR, or reads any recording, and shows what each method of the project costs.
            The time in the JDK counts for the method that called it. The benchmark lists its workloads with -help.
            """.formatted(name);
}

/// Shows which methods of the project cost the most time and memory, for a workload it records first or for a recording that exists.
/// In a recorded workload only the measured work counts, in an existing recording everything the project did.
void profile(Arguments arguments) throws IOException, InterruptedException {
    if (!arguments.isRecording()) {
        runWorkload(arguments);
    }
    var recording = arguments.isRecording() ? Path.of(arguments.subject()) : arguments.recording();
    var benchmark = arguments.isRecording() ? Optional.<String>empty() : Optional.of(arguments.script().getFileName().toString());
    var profile = Profile.of(recording, Subject.of(arguments.classpath(), benchmark));
    if (profile.time().samples() == 0 && benchmark.isPresent()) {
        Log.WARNING.out("no method named rate in the benchmark, so its preparation counts too");
        profile = Profile.of(recording, Subject.of(arguments.classpath(), Optional.empty()));
    }
    if (profile.time().samples() == 0) {
        throw new IllegalArgumentException("no sample of the project in " + recording);
    }
    var lines = profile.lines();
    Log.SYSTEM.out(lines.getFirst());
    lines.stream().skip(1).forEach(Log.INFO::out);
    Log.WARNING.out("%d samples in %s".formatted(profile.time().samples(), recording));
    if (profile.time().samples() < Profile.FEW_SAMPLES) {
        Log.WARNING.out("few samples: record longer with " + SECONDS);
    }
}

void main(String... args) throws Exception {
    IO.println(name + " " + version);
    if (args.length == 0 || args[0].equals("-help")) {
        IO.println(usage());
        return;
    }
    if (args[0].equals("-version")) {
        return;
    }
    try {
        profile(Arguments.of(List.of(args)));
    } catch (IOException | IllegalArgumentException | IllegalStateException failure) {
        Log.ERROR.out(failure.getMessage());
        System.exit(1);
    }
}
