#!/usr/bin/env -S java --source 25
import module jdk.jfr;

interface Boundary {

    String NAME = MethodHandles.lookup().lookupClass().getEnclosingClass().getName();
    String VERSION = "2027-01-01.1";

    /// The target is the name of a workload, or a recording that exists.
    record Arguments(String target, Map<String, String> options) {

        static final String CLASSPATH = "--cp";
        static final String BENCHMARK = "--benchmark";
        static final String SECONDS = "--seconds";
        static final String RECORDING = "--recording";
        static final Set<String> OPTIONS = Set.of(CLASSPATH, BENCHMARK, SECONDS, RECORDING);
        static final String JFR = ".jfr";
        static final Path PROFILES = Path.of("target", "profiles");

        static Arguments of(List<String> arguments) {
            var options = new HashMap<String, String>();
            var targets = new ArrayList<String>();
            for (var index = 0; index < arguments.size(); index++) {
                var argument = arguments.get(index);
                if (!OPTIONS.contains(argument)) {
                    targets.add(argument);
                    continue;
                }
                if (++index == arguments.size()) {
                    throw new IllegalArgumentException(argument + " needs a value");
                }
                options.put(argument, arguments.get(index));
            }
            if (targets.size() != 1 || targets.getFirst().startsWith("-")) {
                throw new IllegalArgumentException("one workload or one recording is needed, see -help");
            }
            return new Arguments(targets.getFirst(), options);
        }

        boolean isRecording() {
            return this.target.endsWith(JFR);
        }

        boolean namesRecording() {
            return this.options.containsKey(RECORDING);
        }

        Path recording() {
            if (isRecording()) {
                return Path.of(this.target);
            }
            if (namesRecording()) {
                return Path.of(this.options.get(RECORDING));
            }
            var slug = this.target.toLowerCase(Locale.ROOT).replaceAll("[^a-z0-9]+", "-");
            return PROFILES.resolve(slug + JFR);
        }

        Path classpath() throws IOException {
            var classpath = this.options.containsKey(CLASSPATH) ? Path.of(this.options.get(CLASSPATH)) : Control.jar();
            if (!Files.exists(classpath)) {
                throw new IllegalArgumentException("nothing at %s, build the project or name its classes with %s".formatted(classpath, CLASSPATH));
            }
            return classpath;
        }

        Path benchmark() throws IOException {
            return this.options.containsKey(BENCHMARK) ? Path.of(this.options.get(BENCHMARK)) : Control.benchmark();
        }

        Entity.Workload workload() throws IOException {
            return new Entity.Workload(this.target, classpath(), benchmark(), this.options.getOrDefault(SECONDS, "10"), recording());
        }
    }

    static void run(List<String> arguments) throws InterruptedException {
        IO.println(NAME + " " + VERSION);
        if (arguments.isEmpty() || arguments.getFirst().equals("-help")) {
            IO.println(usage());
            return;
        }
        if (arguments.getFirst().equals("-version")) {
            return;
        }
        try {
            profile(Arguments.of(arguments));
        } catch (IOException | IllegalArgumentException | IllegalStateException failure) {
            Log.ERROR.out(failure.getMessage());
            System.exit(1);
        }
    }

    static String usage() {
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
                """.formatted(NAME);
    }

    /// Shows which methods of the project cost the most time and memory, for a workload it records first or for a recording that exists.
    static void profile(Arguments arguments) throws IOException, InterruptedException {
        if (!arguments.isRecording()) {
            runWorkload(arguments);
        }
        show(measured(arguments), arguments.recording());
    }

    static void runWorkload(Arguments arguments) throws IOException, InterruptedException {
        var workload = arguments.workload();
        if (!arguments.namesRecording()) {
            Control.keepOutOfGit(Arguments.PROFILES);
        }
        IO.println(Control.run(workload));
    }

    /// In a recorded workload only the measured work counts, in an existing recording everything the project did.
    static Entity.Profile measured(Arguments arguments) throws IOException {
        var classes = Control.classes(arguments.classpath());
        var recording = arguments.recording();
        if (!arguments.isRecording()) {
            var measuredWork = Control.profile(recording, Entity.Scope.ofMeasuredWork(classes, arguments.benchmark()));
            if (!measuredWork.isEmpty()) {
                return measuredWork;
            }
            Log.WARNING.out("no method named rate in the benchmark, so its preparation counts too");
        }
        var everything = Control.profile(recording, Entity.Scope.ofEverything(classes));
        if (everything.isEmpty()) {
            throw new IllegalArgumentException("no sample of the project in " + recording);
        }
        return everything;
    }

    /// `zround` takes the table from this output: it skips the line with the version and every line that contains " samples".
    static void show(Entity.Profile profile, Path recording) {
        Log.SYSTEM.out(Entity.Profile.header());
        profile.rows().forEach(Log.INFO::out);
        Log.WARNING.out("%d samples in %s".formatted(profile.time().samples(), recording));
        if (profile.hasFewSamples()) {
            Log.WARNING.out("few samples: record longer with " + Arguments.SECONDS);
        }
    }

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
}

interface Control {

    String CLASS = ".class";

    /// Runs the workload in a process of its own, so the recording holds nothing of this script.
    /// Returns the last line of the benchmark, which names its speed.
    static String run(Entity.Workload workload) throws IOException, InterruptedException {
        Files.createDirectories(workload.recording().toAbsolutePath().getParent());
        var process = new ProcessBuilder(workload.command()).redirectErrorStream(true).start();
        var output = new String(process.getInputStream().readAllBytes()).strip();
        if (process.waitFor() != 0) {
            throw new IllegalArgumentException("the workload did not run:\n" + output);
        }
        return output.lines().toList().getLast();
    }

    /// Not every project ignores the folder.
    static void keepOutOfGit(Path folder) throws IOException {
        Files.createDirectories(folder);
        Files.writeString(folder.resolve(".gitignore"), "*\n");
    }

    /// Each time sample counts the same; an allocation sample counts with the bytes it stands for.
    static Entity.Profile profile(Path recording, Entity.Scope scope) throws IOException {
        var time = new ArrayList<Entity.Sighting>();
        var allocation = new ArrayList<Entity.Sighting>();
        try (var file = new RecordingFile(recording)) {
            while (file.hasMoreEvents()) {
                var event = file.readEvent();
                switch (event.getEventType().getName()) {
                    case "jdk.ExecutionSample" ->
                        Entity.Sighting.of(event, 1, scope).ifPresent(time::add);
                    case "jdk.ObjectAllocationSample" ->
                        Entity.Sighting.of(event, event.getLong("weight"), scope).ifPresent(allocation::add);
                    default -> {
                    }
                }
            }
        }
        return new Entity.Profile(Entity.Shares.of(time), Entity.Shares.of(allocation));
    }

    /// The names of the classes in a folder or a jar.
    static Set<String> classes(Path classpath) throws IOException {
        if (Files.isDirectory(classpath)) {
            return classesIn(classpath);
        }
        try (var jar = FileSystems.newFileSystem(classpath)) {
            return classesIn(jar.getPath("/"));
        }
    }

    static Set<String> classesIn(Path root) throws IOException {
        try (var files = Files.walk(root)) {
            return files.map(file -> root.relativize(file).toString())
                    .filter(file -> file.endsWith(CLASS))
                    .map(Control::className)
                    .collect(Collectors.toSet());
        }
    }

    static String className(String file) {
        return file.substring(0, file.length() - CLASS.length()).replace('/', '.').replace('\\', '.');
    }

    /// The benchmark of the project: the only file in its folder whose name ends with Bench.
    static Path benchmark() throws IOException {
        try (var files = Files.list(Path.of(""))) {
            var found = files.filter(Files::isRegularFile).filter(Control::isBenchmark).sorted().toList();
            if (found.size() != 1) {
                throw new IllegalStateException("the folder of the project needs one benchmark, a script with a name that ends with Bench, but has "
                        + (found.isEmpty() ? "none" : found.stream().map(Path::toString).collect(Collectors.joining(", "))));
            }
            return found.getFirst();
        }
    }

    static boolean isBenchmark(Path file) {
        return file.toString().endsWith("Bench");
    }

    /// Where zb puts the jar of the project.
    static Path jar() throws IOException {
        var settings = zb();
        return Path.of(settings.getProperty("jar.dir", "zbo/"), settings.getProperty("jar.file.name", "app.jar"));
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
}

interface Entity {

    /// A workload of the benchmark, and where its recording goes.
    record Workload(String name, Path classpath, Path benchmark, String seconds, Path recording) {

        /// The stack depth is above the default of 64, because a cut stack loses the frame of the benchmark, and the sample with it.
        List<String> command() {
            return List.of("java",
                    "-XX:FlightRecorderOptions=stackdepth=256",
                    "-XX:StartFlightRecording=settings=profile,filename=" + this.recording,
                    "--source", "25",
                    "-cp", this.classpath.toString(),
                    this.benchmark.toString(),
                    "--only", this.name,
                    "--seconds", this.seconds);
        }
    }

    /// Where a workload spends its time and its allocations. JFR takes the time samples only from threads that run Java code,
    /// so waiting and native calls, such as writing to disk, are missing.
    record Profile(Shares time, Shares allocation) {

        static final String ROW = "%-44s %9s %11s %11s";
        static final int SHOWN = 15;
        /// Below this, a share of a few percent rests on a handful of samples.
        static final int FEW_SAMPLES = 200;
        static final double SMALLEST_SHARE = 1;
        /// A method with nearly the whole time below it and none of its own only passes the call on.
        static final double PASSES_ON = 95;

        static String header() {
            return ROW.formatted("method", "own time", "with calls", "allocation");
        }

        boolean isEmpty() {
            return this.time.samples() == 0;
        }

        boolean hasFewSamples() {
            return this.time.samples() < FEW_SAMPLES;
        }

        /// The most expensive methods first.
        List<String> rows() {
            return methods()
                    .filter(this::matters)
                    .sorted(byTime().reversed())
                    .limit(SHOWN)
                    .map(this::row)
                    .toList();
        }

        Stream<String> methods() {
            return Stream.concat(this.time.sharesWithCalls().keySet().stream(), this.allocation.ownShares().keySet().stream()).distinct();
        }

        boolean matters(String method) {
            return works(method) || leadsToWork(method);
        }

        boolean works(String method) {
            return this.time.own(method) >= SMALLEST_SHARE || this.allocation.own(method) >= SMALLEST_SHARE;
        }

        boolean leadsToWork(String method) {
            var share = this.time.withCalls(method);
            return share >= SMALLEST_SHARE && share < PASSES_ON;
        }

        Comparator<String> byTime() {
            return Comparator.<String>comparingDouble(this.time::own).thenComparingDouble(this.time::withCalls);
        }

        String row(String method) {
            return ROW.formatted(method,
                    percent(this.time.own(method)),
                    percent(this.time.withCalls(method)),
                    percent(this.allocation.own(method)));
        }

        static String percent(double share) {
            return "%.0f%%".formatted(share);
        }
    }

    /// The share of each method in everything seen, in percent. What ran outside the project is not part of the whole.
    /// The own shares add up to 100, the shares with calls overlap.
    record Shares(int samples, Map<String, Double> ownShares, Map<String, Double> sharesWithCalls) {

        static Shares of(List<Sighting> sightings) {
            var total = sightings.stream().mapToLong(Sighting::weight).sum();
            var ownShares = new HashMap<String, Double>();
            var sharesWithCalls = new HashMap<String, Double>();
            for (var sighting : sightings) {
                var share = 100.0 * sighting.weight() / total;
                ownShares.merge(sighting.method(), share, Double::sum);
                sighting.path().forEach(method -> sharesWithCalls.merge(method, share, Double::sum));
            }
            return new Shares(sightings.size(), ownShares, sharesWithCalls);
        }

        double own(String method) {
            return this.ownShares.getOrDefault(method, 0.0);
        }

        double withCalls(String method) {
            return this.sharesWithCalls.getOrDefault(method, 0.0);
        }
    }

    /// What one sample saw of the project: the method that did the work or called the JDK for it, and every method on the way there.
    /// The path is a set, so a recursive method counts once per sample.
    record Sighting(String method, Set<String> path, long weight) {

        static final Pattern LAMBDA = Pattern.compile("lambda\\$(\\w+)\\$\\d+");

        /// Empty when the sample saw nothing in the scope.
        static Optional<Sighting> of(RecordedEvent event, long weight, Scope scope) {
            var trace = event.getStackTrace();
            if (trace == null || !scope.isMeasured(trace)) {
                return Optional.empty();
            }
            var methods = trace.getFrames().stream()
                    .map(RecordedFrame::getMethod)
                    .filter(scope::isOfProject)
                    .map(Sighting::named)
                    .toList();
            return methods.isEmpty() ? Optional.empty() : Optional.of(new Sighting(methods.getFirst(), Set.copyOf(methods), weight));
        }

        /// The body of a lambda counts for the method that contains it.
        static String named(RecordedMethod method) {
            var type = method.getType().getName();
            return type.substring(type.lastIndexOf('.') + 1) + "." + LAMBDA.matcher(method.getName()).replaceAll("$1");
        }
    }

    /// Which frames count: those of the classes of the project and, for a recorded workload, only below the measured work.
    record Scope(Set<String> classes, Optional<String> benchmark) {

        static final String GENERATED = "$$";
        static final String MEASURED_WORK = "rate";

        static Scope ofEverything(Set<String> classes) {
            return new Scope(classes, Optional.empty());
        }

        /// A benchmark also prepares its data. When its measured work runs in a method named `rate`, only that counts.
        static Scope ofMeasuredWork(Set<String> classes, Path benchmark) {
            return new Scope(classes, Optional.of(benchmark.getFileName().toString()));
        }

        /// The classes that the JVM generates for lambdas only pass the call on.
        boolean isOfProject(RecordedMethod method) {
            var type = method.getType().getName();
            return this.classes.contains(type) && !type.contains(GENERATED);
        }

        boolean isMeasured(RecordedStackTrace trace) {
            return this.benchmark.isEmpty()
                    || trace.getFrames().stream().map(RecordedFrame::getMethod).anyMatch(this::isMeasuredWork);
        }

        boolean isMeasuredWork(RecordedMethod method) {
            return method.getName().equals(MEASURED_WORK) && isOfBenchmark(method.getType().getName());
        }

        boolean isOfBenchmark(String type) {
            return type.equals(this.benchmark.get()) || type.startsWith(this.benchmark.get() + "$");
        }
    }
}

void main(String... args) throws Exception {
    Boundary.run(List.of(args));
}
