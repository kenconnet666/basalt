"""别的语言的叫法整表试一遍，看哪些报错说不出这里怎么写（只有一句 “… has no method 'x'”、“unknown function 'x'”）：
- 方法（METHODS）：Python、JS、Rust、Go、C#、C++、Java、Zig 里字符串、切片、列表、表、集合、数、可空、时间的常用方法名，
  挨个写在这里的值上；
- 函数（FUNCTIONS）：这些语言的内建函数和标准库（json.dumps、Math.max、strings.Join、File.ReadAllText、sys.argv、printf）。

    python -X utf8 tools/check/names.py build/win-debug/basalt.exe [text slice … python js …] [-g]

给了组名只试那几组；-g 另列出猜成了哪个相近的名字、函数各说了什么（说得不相干的也要改）。
说不出的补法：这里有现成一样的方法，在它上面加 @also_called("…")；是另一种写法的，方法写进
selfhost/front/sema/phrasebook.bsl（written_otherwise、on_std），函数写进同一个文件的 functions_elsewhere
和 foreign_library.bsl（一行一条）。提示里教的写法都要真编过。有说不出的名字时退出码是 1。
"""
import os
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

# 每一组：一个这种值怎么来，别的语言在它上面有哪些方法
METHODS = {
    'text': ('const x: []const u8 = "abc";', """
        capitalize casefold center count encode endswith expandtabs find format_map index isalnum isalpha
        isascii isdecimal isdigit isidentifier islower isnumeric isprintable isspace istitle isupper join ljust
        lower lstrip maketrans partition removeprefix removesuffix rfind rindex rjust rpartition rsplit rstrip
        splitlines startswith strip swapcase title translate upper zfill charAt charCodeAt codePointAt concat
        endsWith includes indexOf lastIndexOf localeCompare match matchAll normalize padEnd padStart repeat
        replaceAll search substring substr toLowerCase toUpperCase trimEnd trimStart at slice as_bytes as_str
        bytes char_indices chars chunks contains eq_ignore_ascii_case escape_debug find_map get is_char_boundary
        is_empty lines make_ascii_lowercase matches parse replacen rmatch rsplit_once rsplitn
        split_ascii_whitespace split_at split_inclusive split_off split_terminator split_whitespace splitn
        strip_prefix to_lowercase to_owned to_string to_uppercase trim_end_matches trim_matches
        trim_start_matches into_bytes ContainsAny ContainsRune Count Cut EqualFold Fields FieldsFunc HasPrefix
        HasSuffix IndexByte IndexFunc Map SplitAfter SplitN Title ToTitle TrimFunc TrimLeft TrimPrefix TrimSpace
        IsNullOrEmpty IsNullOrWhiteSpace Insert Remove PadLeft Split ToCharArray charValue isBlank strip_indent
        strip_margin equalsIgnoreCase compareTo compareToIgnoreCase hashCode intern reverse reversed first last
        dropLast take drop is_ascii is_digit to_int to_i32 to_f64 parse_int parse_float to_bytes c_str data
        length size empty append push_str find_first_of find_last_of find_first_not_of starts_with ends_with
        words word_count char_count ascii_lowercase escape unescape quote unquote indent dedent wrap truncate
        ellipsis slugify levenshtein similarity
    """),
    'slice': ('var xs_ = [_]u32{ 3, 1, 2 }; const x: []u32 = xs_[0..];', """
        append extend insert remove pop clear index count sort reverse copy concat every filter find findIndex
        findLast findLastIndex flat flatMap forEach includes indexOf join keys lastIndexOf map push reduce
        reduceRight shift some splice toReversed toSorted toSpliced unshift values with entries fill copyWithin
        at all any binary_search binary_search_by chunk_by chunks chunks_exact contains copy_from_slice
        copy_within dedup drain ends_with fill_with first first_mut group_by is_sorted iter iter_mut last max
        max_by max_by_key min min_by_key partition partition_point position rchunks repeat rotate_left
        rotate_right rposition select_nth_unstable sort_by_key sort_unstable sort_by_cached_key split split_at
        split_first split_last starts_with swap swap_with_slice to_vec windows zip enumerate skip take step_by
        sum product fold scan unzip cycle chain rev flatten cloned collect BinarySearch Clip Clone Compact
        Contains ContainsFunc Delete Equal Index IndexFunc Insert Max Replace Reverse Sort SortFunc
        SortStableFunc Grow Aggregate All Any Average Cast Chunk Concat Count DefaultIfEmpty Distinct DistinctBy
        ElementAt Except First FirstOrDefault GroupBy Intersect Join Last MaxBy MinBy OrderBy OrderByDescending
        Prepend Select SelectMany SequenceEqual Single Skip SkipWhile Sum Take TakeWhile ToArray ToDictionary
        ToHashSet ToList Union Where Zip accumulate adjacent_find copy_if count_if equal find_if for_each
        generate iota is_permutation lower_bound max_element merge min_element minmax mismatch next_permutation
        nth_element partial_sort partial_sum random_shuffle remove_if replace_if rotate shuffle sample
        stable_sort transform unique upper_bound size empty front back begin data choice most_common median mean
        variance stddev percentile argmax argmin argsort cumsum diff
    """),
    'list': ('var x = List(u32).init(mem.c_allocator());', """
        append extend insert remove pop clear index count sort reverse copy push_back pop_back emplace_back
        push_front pop_front erase resize reserve shrink_to_fit capacity assign front back empty size at push
        splice shift unshift concat slice indexOf includes forEach append_slice extend_from_slice with_capacity
        truncate swap_remove retain drain dedup split_off insert_slice remove_range is_empty into_boxed_slice
        as_slice iter leak pop_if resize_with first last get Add AddRange RemoveAt RemoveAll RemoveRange Insert
        InsertRange Contains IndexOf Clear ToArray Sort Count Capacity TrimExcess EnsureCapacity add addAll
        addFirst addLast removeFirst removeLast removeIf set isEmpty subList appendSlice ensureTotalCapacity
        ensureUnusedCapacity orderedRemove swapRemove toOwnedSlice clearRetainingCapacity clearAndFree getLast
        appendNTimes appendAssumeCapacity addOne deinit free delete dispose
    """),
    'map': ('var x: HashMap([]const u8, u32) = .{};', """
        clear copy get items keys pop popitem setdefault update values fromkeys has set delete entries forEach
        size and_modify contains_key drain entry extend get_key_value get_mut get_or_insert_with insert
        into_keys into_values is_empty iter iter_mut keys_mut or_default or_insert or_insert_with remove
        remove_entry retain try_insert values_mut with_capacity reserve len Add AddOrUpdate ContainsKey
        ContainsValue GetValueOrDefault Keys Values Remove TryAdd TryGetValue Count put putIfAbsent
        computeIfAbsent computeIfPresent compute merge getOrDefault containsKey containsValue entrySet keySet
        replaceAll isEmpty find count erase emplace try_emplace insert_or_assign at operator_get begin empty
        bucket_count fetchPut getOrPut getOrPutValue getPtr putNoClobber removeByPtr swapRemove clone filter map
        to_list increment inc group
    """),
    'set': ('var x: Set(u32) = .{};', """
        add clear copy difference difference_update discard intersection intersection_update isdisjoint issubset
        issuperset pop remove symmetric_difference union update has delete forEach size values contains insert
        is_disjoint is_subset is_superset replace take drain retain iter is_empty Add Contains ExceptWith
        IntersectWith IsSubsetOf Overlaps UnionWith Remove addAll containsAll removeAll retainAll toggle put get
        len to_list
    """),
    'num': ('const x: i32 = 7;', """
        abs pow sqrt min max clamp signum sign is_positive is_negative count_ones count_zeros leading_zeros
        trailing_zeros rotate_left swap_bytes reverse_bits to_be to_le to_be_bytes to_le_bytes checked_add
        checked_sub checked_mul checked_div saturating_add saturating_sub wrapping_add wrapping_mul
        overflowing_add div_euclid rem_euclid ilog2 ilog10 isqrt abs_diff next_power_of_two is_power_of_two gcd
        lcm is_even is_odd to_string to_f64 as_f64 to_hex to_binary digits bit_length bit_count popcount toFixed
        toString toPrecision toExponential valueOf floor ceil round trunc is_nan is_finite is_infinite
        to_degrees to_radians hypot exp ln log log10 log2 cbrt sin cos mul_add recip fract cmp partial_cmp
        total_cmp compareTo Equals between in_range is_prime factorial sqr squared cube
    """),
    'float': ('const x: f64 = 7.5;', """
        abs powi powf sqrt cbrt min max clamp signum is_sign_negative is_nan is_finite is_infinite is_normal
        to_degrees to_radians hypot exp exp2 exp_m1 ln ln_1p log log10 log2 sin cos tan asin acos atan atan2
        sinh cosh tanh sin_cos mul_add recip fract floor ceil round trunc round_ties_even copysign to_bits
        from_bits total_cmp as_integer_ratio is_integer hex toFixed rint nearbyint lround modf frexp ldexp
        approx_eq almost_equal lerp smoothstep
    """),
    'optional': ('const x: ?u32 = 7;', """
        unwrap expect unwrap_or unwrap_or_else unwrap_or_default is_some is_none is_some_and map map_or
        map_or_else and_then or or_else ok_or ok_or_else filter take replace insert get_or_insert xor zip
        flatten as_ref as_mut copied cloned iter HasValue Value GetValueOrDefault isPresent isEmpty get orElse
        orElseGet orElseThrow ifPresent has_value value value_or and_also unwrap_unchecked inspect
    """),
    'result': ('const x = may();', """
        unwrap expect unwrap_or unwrap_or_else unwrap_or_default is_ok is_err ok err map map_err map_or and_then
        or_else context with_context unwrap_err expect_err iter inspect_err flatten copied has_value error value
        value_or get
    """),
    'duration': ('const x = time.Duration.from_secs(5);', """
        as_secs as_millis as_micros as_nanos as_secs_f64 as_secs_f32 subsec_millis total_seconds seconds minutes
        hours days milliseconds microseconds nanoseconds Seconds Milliseconds Minutes TotalSeconds count
        in_seconds to_seconds in_millis ms secs millis micros nanos checked_add saturating_sub mul_f64 mul div
        div_duration is_zero abs_diff toMillis getSeconds round truncate Round Truncate String
    """),
    'instant': ('const x = time.Instant.now();', """
        elapsed duration_since checked_sub add sub Sub Since since until read lap reset restart stop elapsed_ms
        elapsed_seconds Elapsed ElapsedMilliseconds Stop Restart to_ms as_ms unix timestamp
    """),
    'date': ('const x = DateTime.now_utc();', """
        year month day hour minute second weekday isoweekday isoformat strftime strptime timestamp date time
        replace timetuple astimezone utcoffset ctime toordinal getFullYear getMonth getDate getDay getHours
        getMinutes getSeconds getTime getTimezoneOffset toISOString toLocaleDateString toJSON setDate setHours
        Add AddDate Sub Before After Equal Format Unix UnixMilli UnixNano Truncate Round Year Month Day Hour
        YearDay Weekday ISOWeek In UTC Local AddDays AddMonths AddHours DayOfWeek DayOfYear ToString to_rfc3339
        to_rfc2822 format with_timezone num_days signed_duration_since and_hms day_of_year day_of_week week
        start_of_day end_of_month add_days add_months plus_days minus_days plusDays minusDays isBefore isAfter
        toEpochSecond to_unix_ms is_leap_year
    """),
}

# 每种语言随手就用的函数和模块函数。括号里是实参：x 切片、s 文字、n 整数、f 小数；没有括号的是个值
FUNCTIONS = {
    'python': """
        len(x) print(x) range(n) sorted(x) enumerate(x) zip(x,x) input(s) open(s) isinstance(n,n) int(s) str(n)
        float(s) abs(n) min(n,n) max(n,n) sum(x) reversed(x) map(n,x) filter(n,x) any(x) all(x) ord(s) chr(n)
        hex(n) bin(n) oct(n) round(f) divmod(n,n) pow(n,n) id(n) hash(s) type(n) repr(s) iter(x) next(x) list(x)
        dict(x) set(x) tuple(x) bytes(s) exit(n) quit() eval(s) exec(s) getattr(n,s) hasattr(n,s) format(n,s)
        globals() locals() dir(n) vars(n) super() slice(n,n) frozenset(x) bytearray(n) memoryview(s)
        breakpoint() json.dumps(n) json.loads(s) json.dump(n,s) json.load(s) os.path.join(s,s) os.path.exists(s)
        os.listdir(s) os.environ os.getcwd() os.remove(s) os.makedirs(s) os.getenv(s) os.getpid() os.system(s)
        os.walk(s) os.rename(s,s) os.stat(s) sys.argv sys.exit(n) sys.stdin sys.stdout sys.stderr sys.platform
        time.time() time.sleep(f) time.perf_counter() time.monotonic() time.strftime(s) datetime.now()
        datetime.utcnow() timedelta(n) random.random() random.randint(n,n) random.choice(x) random.shuffle(x)
        random.uniform(f,f) random.sample(x,n) random.seed(n) math.sqrt(f) math.pi math.floor(f) math.ceil(f)
        math.sin(f) math.log(f) math.pow(f,f) math.inf math.isnan(f) math.factorial(n) math.gcd(n,n)
        math.hypot(f,f) math.exp(f) math.log2(f) math.log10(f) math.atan2(f,f) math.radians(f) math.degrees(f)
        math.fabs(f) math.trunc(f) math.copysign(f,f) math.prod(x) math.comb(n,n) math.isqrt(n) re.match(s,s)
        re.search(s,s) re.sub(s,s,s) re.findall(s,s) re.compile(s) re.split(s,s) subprocess.run(x)
        threading.Thread(n) threading.Lock() asyncio.run(n) asyncio.sleep(f) itertools.chain(x,x)
        functools.reduce(n,x) collections.defaultdict(n) collections.Counter(x) collections.deque(x)
        heapq.heappush(x,n) bisect.bisect_left(x,n) shutil.copy(s,s) shutil.rmtree(s) tempfile.mkdtemp()
        uuid.uuid4() hashlib.sha256(s) hashlib.md5(s) base64.b64encode(s) base64.b64decode(s)
        csv.reader(s) csv.writer(s) argparse.ArgumentParser() logging.info(s)
        logging.error(s) copy.deepcopy(n) pathlib.Path(s) urllib.request.urlopen(s) requests.get(s)
        traceback.print_exc() string.ascii_lowercase operator.itemgetter(n) textwrap.dedent(s) glob.glob(s)
        zipfile.ZipFile(s) gzip.open(s) socket.socket() secrets.token_hex(n) statistics.mean(x)
        decimal.Decimal(s) fractions.Fraction(n,n) queue.Queue() pickle.dumps(n) sqlite3.connect(s)
    """,
    'js': """
        console.log(n) console.error(s) console.time(s) Math.max(n,n) Math.min(n,n) Math.floor(f) Math.ceil(f)
        Math.round(f) Math.abs(n) Math.sqrt(f) Math.pow(f,f) Math.random() Math.PI Math.sin(f) Math.trunc(f)
        Math.sign(f) Math.hypot(f,f) Math.log(f) Math.log2(f) Math.atan2(f,f) Math.cbrt(f) Math.imul(n,n)
        Math.clz32(n) JSON.stringify(n) JSON.parse(s) Object.keys(n) Object.values(n) Object.entries(n)
        Object.assign(n,n) Object.freeze(n) Array.from(x) Array.isArray(x) Array.of(n) Number(s) String(n)
        Boolean(n) Number.parseInt(s) Number.isInteger(f) Number.MAX_SAFE_INTEGER Number.isNaN(f) parseInt(s)
        parseFloat(s) isNaN(f) isFinite(f) setTimeout(n,n) setInterval(n,n) clearTimeout(n) setImmediate(n)
        queueMicrotask(n) Date.now() Promise.all(x) Promise.resolve(n) BigInt(s) encodeURIComponent(s)
        decodeURIComponent(s) encodeURI(s) btoa(s) atob(s) fetch(s) alert(s) prompt(s) structuredClone(n)
        process.argv process.env process.exit(n) process.cwd() process.stdout process.nextTick(n)
        process.hrtime() process.memoryUsage() require(s) fs.readFileSync(s) fs.writeFileSync(s,s)
        fs.existsSync(s) fs.readdirSync(s) fs.mkdirSync(s) fs.unlinkSync(s) path.join(s,s) path.resolve(s)
        path.basename(s) path.dirname(s) path.extname(s) performance.now() crypto.randomUUID()
        crypto.randomBytes(n) crypto.createHash(s) Buffer.from(s) Buffer.alloc(n) String.fromCharCode(n)
        Reflect.ownKeys(n) undefined NaN Infinity window document module exports __dirname __filename
    """,
    'rust': """
        Vec.new() String.new() String.from(s) Box.new(n) Rc.new(n) Arc.new(n) RefCell.new(n) Cell.new(n)
        Mutex.new(n) RwLock.new(n) HashMap.new() HashSet.new() BTreeMap.new() VecDeque.new() BinaryHeap.new()
        Some(n) Ok(n) Err(n) None drop(n) panic(s) println(s) eprintln(s) format(s) print(s) vec(n) assert(n)
        assert_eq(n,n) assert_ne(n,n) debug_assert(n) unreachable() todo() unimplemented() dbg(n) matches(n,n)
        write(n,s) writeln(n,s) include_str(s) include_bytes(s) env(s) concat(s,s) stringify(n) size_of(n)
        align_of(n) transmute(n) swap(n,n) replace(n,n) Duration.from_millis(n) Instant.now()
        SystemTime.now() Path.new(s) PathBuf.from(s) File.open(s) File.create(s) Command.new(s)
        TcpStream.connect(s) TcpListener.bind(s) Ordering.Less AtomicUsize.new(n) spawn(n) channel()
        Default.default() i32.MAX u32.MAX f64.EPSILON u32.BITS f64.NAN f64.INFINITY
    """,
    'go': """
        fmt.Println(s) fmt.Printf(s) fmt.Sprintf(s) fmt.Errorf(s) fmt.Fprintf(n,s) fmt.Sscanf(s,s) fmt.Scanln(n)
        strings.Join(x,s) strings.Split(s,s) strings.Contains(s,s) strings.Builder strings.Fields(s)
        strings.Repeat(s,n) strings.Replace(s,s,s,n) strings.ToLower(s) strings.TrimSpace(s)
        strings.HasPrefix(s,s) strings.NewReader(s) strconv.Itoa(n) strconv.Atoi(s) strconv.ParseInt(s,n,n)
        strconv.ParseFloat(s,n) strconv.ParseBool(s) strconv.FormatInt(n,n) strconv.Quote(s) os.Args os.Exit(n)
        os.Open(s) os.Create(s) os.ReadFile(s) os.WriteFile(s,s,n) os.Getenv(s) os.Stdin os.Stdout os.Stderr
        os.Remove(s) os.MkdirAll(s,n) os.Stat(s) os.Getwd() os.Hostname() io.ReadAll(n) io.Copy(n,n) io.EOF
        io.Reader io.WriteString(n,s) bufio.NewReader(n) bufio.NewScanner(n) bufio.NewWriter(n) errors.New(s)
        errors.Is(n,n) errors.As(n,n) errors.Wrap(n,s) sort.Slice(x,n) sort.Ints(x) sort.Strings(x)
        sort.Search(n,n) slices.Sort(x) slices.Contains(x,n) maps.Keys(n) time.Now() time.Since(n) time.Sleep(n)
        time.Second time.Millisecond time.After(n) time.Tick(n) time.NewTicker(n) sync.Mutex sync.WaitGroup
        sync.Once atomic.AddInt64(n,n) context.Background() context.WithTimeout(n,n) http.Get(s)
        http.HandleFunc(s,n) http.ListenAndServe(s,n) http.StatusOK json.Marshal(n) json.Unmarshal(s,n)
        json.NewDecoder(n) filepath.Join(s,s) filepath.Base(s) filepath.Walk(s,n) path.Join(s,s) math.MaxInt64
        math.Sqrt(f) math.Floor(f) math.Inf(n) math.Abs(f) math.Max(f,f) math.MaxFloat64 rand.Intn(n)
        rand.Float64() regexp.MustCompile(s) log.Println(s) log.Fatal(s) log.Printf(s) make(n) new(n) len(x)
        cap(x) append(x,n) copy(x,x) delete(n,n) panic(s) recover() close(n) print(s) bytes.Buffer
        bytes.Equal(s,s) utf8.RuneCountInString(s) hex.EncodeToString(s) base64.StdEncoding sha256.Sum256(s)
        md5.Sum(s) runtime.NumCPU() runtime.GC() exec.Command(s) flag.String(s,s,s) flag.Parse()
        reflect.TypeOf(n) reflect.DeepEqual(n,n) binary.LittleEndian template.New(s) iota
    """,
    'c': """
        printf(s) fprintf(n,s) sprintf(s,s) snprintf(s,n,s) puts(s) putchar(n) getchar() gets(s) fgets(s,n,n)
        scanf(s) sscanf(s,s) malloc(n) calloc(n,n) realloc(s,n) free(s) memcpy(s,s,n) memmove(s,s,n)
        memset(s,n,n) memcmp(s,s,n) strlen(s) strcmp(s,s) strncmp(s,s,n) strcpy(s,s) strncpy(s,s,n) strcat(s,s)
        strchr(s,n) strrchr(s,n) strstr(s,s) strtok(s,s) strdup(s) atoi(s) atof(s) strtol(s,n,n) strtod(s,n)
        abs(n) labs(n) fabs(f) sqrt(f) pow(f,f) floor(f) ceil(f) sin(f) fmod(f,f) exp(f) log(f) atan2(f,f)
        rand() srand(n) time(n) clock() exit(n) abort() atexit(n) getenv(s) system(s) fopen(s,s) fclose(n)
        fread(s,n,n,n) fwrite(s,n,n,n) fseek(n,n,n) ftell(n) remove(s) rename(s,s) qsort(x,n,n,n)
        bsearch(n,x,n,n,n) isalpha(n) isdigit(n) isspace(n) toupper(n) tolower(n) assert(n) perror(s)
        strerror(n) errno stdin stdout stderr sizeof(n) offsetof(n,n) alignof(n) usleep(n) sleep(n)
        pthread_create(n,n,n,n) va_start(n,n) setjmp(n) signal(n,n) EOF NULL INT_MAX SIZE_MAX UINT32_MAX DBL_MAX
        RAND_MAX M_PI BUFSIZ EXIT_FAILURE
    """,
    'csharp': """
        Console.WriteLine(s) Console.Write(s) Console.ReadLine() Console.Error Console.Clear()
        File.ReadAllText(s) File.WriteAllText(s,s) File.Exists(s) File.ReadAllLines(s) File.Delete(s)
        File.Copy(s,s) Directory.GetFiles(s) Directory.CreateDirectory(s) Path.Combine(s,s) Path.GetExtension(s)
        Path.GetFileName(s) Math.Max(n,n) Math.Clamp(n,n,n) Math.Abs(n) Math.PI Math.Round(f) Convert.ToInt32(s)
        Convert.ToString(n) Convert.ToBase64String(s) Int32.Parse(s) Environment.Exit(n)
        Environment.GetEnvironmentVariable(s) Environment.NewLine Environment.CurrentDirectory
        Environment.ProcessorCount Environment.TickCount DateTime.Now DateTime.UtcNow DateTime.Parse(s)
        TimeSpan.FromSeconds(n) TimeSpan.FromMilliseconds(n) Stopwatch.StartNew() Thread.Sleep(n) Task.Run(n)
        Task.Delay(n) Task.WhenAll(x) Parallel.For(n,n,n) Guid.NewGuid() Random.Shared String.Format(s,n)
        String.Join(s,x) String.IsNullOrEmpty(s) String.Empty Array.Sort(x) Array.Empty() Enumerable.Range(n,n)
        Encoding.UTF8 JsonSerializer.Serialize(n) JsonSerializer.Deserialize(s) Regex.Match(s,s)
        Regex.Replace(s,s,s) GC.Collect() Debug.Assert(n) Debug.WriteLine(s) Process.Start(s) nameof(n)
        typeof(n) HttpClient() StringBuilder() Interlocked.Increment(n) Enum.Parse(s) Enum.GetValues(n)
        BitConverter.GetBytes(n) Buffer.BlockCopy(x,n,x,n,n)
    """,
    'java': """
        System.out.println(s) System.err.println(s) System.currentTimeMillis() System.nanoTime() System.exit(n)
        System.getenv(s) System.getProperty(s) System.arraycopy(x,n,x,n,n) System.lineSeparator() System.gc()
        System.identityHashCode(n) Integer.parseInt(s) Integer.toString(n) Integer.valueOf(s) Integer.MAX_VALUE
        Integer.toHexString(n) Integer.toBinaryString(n) Integer.compare(n,n) Integer.bitCount(n)
        Long.parseLong(s) Double.parseDouble(s) Double.compare(f,f) Double.isNaN(f) Character.isDigit(n)
        Character.isLetter(n) Character.toUpperCase(n) Character.getNumericValue(n) Boolean.parseBoolean(s)
        Arrays.asList(n) Arrays.sort(x) Arrays.toString(x) Arrays.fill(x,n) Arrays.copyOf(x,n)
        Arrays.equals(x,x) Arrays.stream(x) Collections.sort(x) Collections.reverse(x) Collections.emptyList()
        Collections.max(x) List.of(n) Map.of(n,n) Set.of(n) Optional.of(n) Optional.empty() Objects.equals(n,n)
        Objects.hash(n) Objects.requireNonNull(n) Thread.sleep(n) Thread.currentThread() Files.readString(s)
        Files.readAllLines(s) Files.exists(s) Files.list(s) Paths.get(s) Executors.newFixedThreadPool(n)
        CompletableFuture.supplyAsync(n) LocalDate.now() LocalDateTime.now() Instant.now() Duration.ofSeconds(n)
        ThreadLocalRandom.current() Stream.of(n) IntStream.range(n,n) Collectors.toList() UUID.randomUUID()
        Pattern.compile(s) String.valueOf(n) String.format(s,n) String.join(s,x) Runtime.getRuntime() Scanner(n)
        StringBuilder() println(s) listOf(n) mutableListOf(n) mapOf(n) arrayOf(n) emptyList() setOf(n)
        buildString(n) require(n) check(n) error(s) TODO() repeat(n) lazy(n) readLine() readln() maxOf(n,n)
        minOf(n,n) coerceIn(n,n)
    """,
    'cpp': """
        std.cout std.cerr std.cin std.endl std.string(s) std.vector(n) std.map(n) std.unordered_map(n)
        std.move(n) std.forward(n) std.swap(n,n) std.sort(x) std.max(n,n) std.min(n,n) std.to_string(n)
        std.stoi(s) std.stod(s) std.make_unique(n) std.make_shared(n) std.make_pair(n,n) std.make_tuple(n,n)
        std.get(n) std.tie(n,n) std.optional(n) std.nullopt std.variant(n) std.visit(n,n) std.function(n)
        std.thread(n) std.mutex std.lock_guard(n) std.atomic(n) std.chrono.steady_clock
        std.this_thread.sleep_for(n) std.ifstream(s) std.ofstream(s) std.getline(n,n) std.stringstream()
        std.format(s,n) std.print(s) std.println(s) std.cout.write(s) std.find(x,n) std.accumulate(x,n)
        std.abs(n) std.numeric_limits(n) std.filesystem.exists(s) std.regex(s) std.random_device()
        std.mt19937(n) std.uniform_int_distribution(n,n) std.exit(n) std.terminate() std.runtime_error(s)
        std.string_view(s) std.span(x) std.array(n) std.size(x) std.begin(x) std.exchange(n,n) std.clamp(n,n,n)
        std.bit_cast(n) std.popcount(n) std.hash(n) std.async(n) static_cast(n) reinterpret_cast(n)
        const_cast(n) dynamic_cast(n) decltype(n) static_assert(n) typeid(n) std.ranges.sort(x) std.cout.flush()
    """,
    'zig': """
        std.debug.print(s,n) std.debug.assert(n) std.log.info(s,n) std.log.err(s,n) std.mem.eql(n,s,s)
        std.mem.copy(n,s,s) std.mem.indexOf(n,s,s) std.mem.startsWith(n,s,s) std.mem.splitScalar(n,s,n)
        std.mem.tokenize(n,s,s) std.mem.trim(n,s,s) std.mem.zeroes(n) std.mem.asBytes(n) std.mem.readInt(n,s,n)
        std.mem.sort(n,x,n,n) std.mem.span(s) std.mem.Allocator std.heap.page_allocator std.heap.c_allocator
        std.heap.GeneralPurposeAllocator(n) std.heap.ArenaAllocator.init(n) std.ArrayList(n)
        std.AutoHashMap(n,n) std.StringHashMap(n) std.fmt.allocPrint(n,s,n) std.fmt.bufPrint(s,s,n)
        std.fmt.parseInt(n,s,n) std.fmt.parseFloat(n,s) std.fs.cwd() std.fs.path.join(n,x) std.io.getStdOut()
        std.io.getStdIn() std.process.args() std.process.exit(n) std.process.argsAlloc(n)
        std.time.milliTimestamp() std.time.sleep(n) std.time.ns_per_s std.time.Timer.start() std.math.maxInt(n)
        std.math.pi std.math.sqrt(f) std.math.clamp(n,n,n) std.math.cast(n,n) std.math.pow(n,f,f)
        std.testing.expect(n) std.testing.expectEqual(n,n) std.testing.allocator std.meta.fields(n)
        std.meta.eql(n,n) std.Thread.spawn(n,n,n) std.Thread.Mutex std.Thread.sleep(n) std.atomic.Value(n)
        std.json.parseFromSlice(n,n,s,n) std.json.stringify(n,n,n) std.crypto.random
        std.rand.DefaultPrng.init(n) std.hash.Wyhash.hash(n,s) std.sort.sort(n,x,n,n) std.unicode.utf8Decode(s)
        std.ascii.isDigit(n) std.ascii.toLower(n) std.builtin std.http.Client std.net.tcpConnectToHost(n,s,n)
        std.BoundedArray(n,n) std.enums.values(n) std.EnumMap(n,n) std.ComptimeStringMap(n,n)
    """,
}

# 每一组写一个实参时给什么
ARG = {
    'text': '"b"', 'slice': '1', 'list': '1', 'map': '"k"', 'set': '1', 'num': '2', 'float': '2.0',
    'optional': '1', 'result': '1', 'duration': '2', 'instant': '2', 'date': '2',
}
METHOD_HEAD = """import std.core.mem;
import std.core.time;
import std.core.time.{DateTime};
import std.core.collections.{List, HashMap, Set};

fn may() !u32 { return 1; }
"""


def ask(exe, folder, kind, guesses):
    decl, words = METHODS[kind]
    names = list(dict.fromkeys(words.split()))
    arg = ARG[kind]
    calls = ['', arg, f'{arg}, {arg}', '|v| => v == v']
    lines = [f'fn f{i}_{j}() void {{ {decl} _ = x.{n}({c}); }}'
             for i, n in enumerate(names) for j, c in enumerate(calls)]
    runs = [f'    f{i}_{j}();' for i in range(len(names)) for j in range(len(calls))]
    file = os.path.join(folder, f'p_{kind}.bsl')
    with open(file, 'w', encoding='utf-8', newline='\n') as out:
        out.write(METHOD_HEAD + '\n'.join(lines) + '\npub fn main() void {\n' + '\n'.join(runs) + '\n}\n')
    r = subprocess.run([exe, 'check', file], capture_output=True, text=True, encoding='utf-8',
                       env={**os.environ, 'BASALT_DAEMON': '0'}, stdin=subprocess.DEVNULL)
    said = {}
    for m in re.finditer(rf'p_{kind}\.bsl:(\d+):\d+: error\[\w+\]: (.*)', r.stdout + r.stderr):
        said.setdefault(int(m[1]), []).append(m[2])
    if not said:
        sys.exit(f'{kind}: no errors at all, the check itself went wrong:\n{(r.stdout + r.stderr)[:800]}')
    base = METHOD_HEAD.count('\n') + 1
    silent, near = [], []
    for i, n in enumerate(names):
        words = [x for j in range(len(calls)) for x in said.get(base + i * len(calls) + j, [])
                 if re.search(r"has no (method|function|field) '", x)]
        if not words:
            continue
        good = [x for x in words if re.search(r'did you mean|: |; |\(', x.split('has no', 1)[1])]
        if not good:
            silent.append(n)
        elif all('did you mean' in x for x in good):
            near.append((n, re.search(r"did you mean '([^']*)'", good[0])[1]))
    print(f'== {kind}: {len(names)} names, {len(silent)} with nothing said')
    if silent:
        print('   ' + ' '.join(silent))
    if guesses and near:
        print('   guessed: ' + ' '.join(f'{a}→{b}' for a, b in near))
    return len(names), len(silent)


FUNCTION_HEAD = """import std.core.fmt;
import std.core.json;
import std.core.math;
import std.core.mem;
import std.core.random;
import std.core.seq;
import std.core.text;
import std.core.time;
import std.io;
import std.http;

"""
GIVEN = {'x': 'xs', 's': '"abc"', 'n': 'n', 'f': 'f'}
# 只说了没有、没说怎么写的
BARE = re.compile(
    r"(unknown (name|function|builtin|type) '[^']*'|module '[^']*' has no '[^']*'|"
    r".* has no (method|function|field|member) '[^']*')")


def ask_function(exe, folder, kind, i, call):
    path, args = re.match(r'([\w.]+)(?:\((.*)\))?$', call).groups()
    written = path if args is None else f"{path}({', '.join(GIVEN[a] for a in args.split(',') if a)})"
    file = os.path.join(folder, f'{kind}{i}.bsl')
    with open(file, 'w', encoding='utf-8', newline='\n') as out:
        out.write(FUNCTION_HEAD + f'fn use(xs: []u32, n: i32, f: f64) void {{ _ = {written}; _ = xs; _ = n; _ = f; }}\n'
                  'pub fn main() void {\n    var b = [_]u32{ 3, 1 };\n    use(b[0..], 1, 2.0);\n}\n')
    r = subprocess.run([exe, 'check', file], capture_output=True, text=True, encoding='utf-8',
                       env={**os.environ, 'BASALT_DAEMON': '0'}, stdin=subprocess.DEVNULL)
    return [m[1] for m in re.finditer(r'\.bsl:\d+:\d+: error\[\w+\]: (.*)', r.stdout + r.stderr)]


def ask_functions(exe, folder, kind, said):
    calls = FUNCTIONS[kind].split()
    with ThreadPoolExecutor(os.cpu_count() * 2 // 3) as pool: # 一个名字一个文件：一样的报错会并成一条
        got = list(pool.map(lambda p: ask_function(exe, folder, kind, *p), enumerate(calls)))
    silent = [c for c, words in zip(calls, got) if words and all(BARE.fullmatch(w) for w in words)]
    print(f'== {kind}: {len(calls)} names, {len(silent)} with nothing said')
    if silent:
        print('   ' + ' '.join(silent))
    if said:
        for c, words in zip(calls, got):
            print(f'   {c}: {words[0] if words else "fine as it is"}')
    return len(calls), len(silent)


def main():
    exe = os.path.abspath(sys.argv[1])
    only = [a for a in sys.argv[2:] if not a.startswith('-')] or [*METHODS, *FUNCTIONS]
    more = '-g' in sys.argv
    with tempfile.TemporaryDirectory(prefix='basalt-names-') as folder:
        counts = [(ask if kind in METHODS else ask_functions)(exe, folder, kind, more) for kind in only]
    bad = sum(b for _, b in counts)
    print(f'{sum(n for n, _ in counts)} names, {bad} with nothing said')
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
