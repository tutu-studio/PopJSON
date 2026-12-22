# PopJSON

[![CI](https://github.com/tutu-studio/PopJSON/actions/workflows/ci.yml/badge.svg)](https://github.com/tutu-studio/PopJSON/actions/workflows/ci.yml)
[![Swift 6.3+](https://img.shields.io/badge/Swift-6.3%2B-0071E3.svg)](https://swift.org)
[![Platforms](https://img.shields.io/badge/Platforms-macOS%2015%20%7C%20iOS%2018%20%7C%20watchOS%2011%20%7C%20tvOS%2018%20%7C%20visionOS%202%20%7C%20Linux-6E6E73.svg)](#why-popjson)
[![License: MIT](https://img.shields.io/badge/License-MIT-6E6E73.svg)](LICENSE)

A **pure-Swift, zero-dependency**, high-performance UTF-8 JSON parser, writer, and `Codable` library built for Apple platforms and Linux.

> **Powered by PopJSON in Production**: PopJSON is the core JSON engine behind **[PopAgent](https://popagent.ai)** — a native Swift AI agent for macOS, iOS, watchOS, and Linux — driving real-time LLM streaming responses, multi-megabyte JSONL session journals, MCP JSON-RPC frames, and high-throughput transcript replay across Apple Silicon and Linux.

PopJSON is designed from the ground up for Swift value types and Swift's ABI. **You do not need `JSONValue` or any PopJSON-specific types to get its speed**: drop `PopJSONDecoder` and `PopJSONEncoder` onto ordinary, unmodified `Codable` structs and standard Swift collections for **1.8×–6.8×** speedups over `Foundation` (and up to **16×** when opting into schemaless `JSONValue` or single-pass cursor APIs).

[![Why is PopJSON so fast? Compare the PopJSON and swift-yyjson decoders step by step.](docs/architecture-preview.png)](https://tutu-studio.github.io/PopJSON/architecture.html?lang=en)

**[▶ Play the interactive walkthrough](https://tutu-studio.github.io/PopJSON/architecture.html?lang=en) · [中文交互演示](https://tutu-studio.github.io/PopJSON/architecture.html)**

## Why PopJSON?

- **Pure Swift, zero external dependencies**: No C libraries, no unsafe C-interop build/audit surface, zero transitive dependencies in consumers' `Package.resolved`.
- **Portable & minimal footprint**: Supports macOS 15+, iOS 18+, tvOS 18+, watchOS 11+ (including `arm64_32`), visionOS 2+, and Linux (`swift-tools-version: 6.3`); uses `FoundationEssentials` where available (Linux / non-Darwin) with zero `CoreFoundation`, `FoundationInternationalization`, or ICU linkage.
- **Four progressive API tiers** — pay only for the abstraction you need:
  1. **Drop-in Standard `Codable`**: `PopJSONDecoder` & `PopJSONEncoder` work with any existing `Codable` struct, enum, array, or dictionary — zero model changes required (**1.8×–6.9× vs Foundation**, up to **1.15 GB/s** encode / **997 MB/s** decode), with `Sendable` support for `key*Strategy` (`snake_case` / `.custom`), `outputFormatting` (`.prettyPrinted`, `.indentationTwoSpaces`, `.sortedKeys`, `.escapeSlashes`, `.escapeUnicode`, `.newlineAtEnd`), `nonConformingFloat*Strategy`, pure-Swift `.iso8601` / `.base64` / `.custom` Date & Data strategies, and `userInfo`.
  2. **Read-Only Lazy DOM (`PopJSONDocument`)**: Zero-bridging, `Sendable` tape-backed DOM for fast sparse reads, RFC 6901 JSON Pointer (`doc[pointer: "/a~1b/0"]`), zero-copy UTF-8 string/number inspection, lossless `compactJSONData()` and `formattedJSONData(options:)`, and zero-reparse subtree `Codable` decoding (**up to 2.10 GB/s** parse-only, **2.04 GB/s** sparse access).
  3. **Schemaless AST & JSONL**: `JSONValue`, `DirectJSONTree`, `DirectJSONLines`, plus in-memory `JSONValueEncoder` / `JSONValueDecoder` (**418–664 MB/s**).
  4. **Single-Pass Cursor & Streaming Writer**: `DirectJSONParser` & `DirectJSONWriter` for hot paths that bypass `Codable` containers entirely (**up to 1.91 GB/s** sparse / **1.39 GB/s** full decode).
- **Strict RFC 8259 & UTF-8 compliance (plus opt-in JSON5 1.0.0)**: Full UTF-8 sequence validation, surrogate-pair handling, unescaped control-character rejection, configurable nesting depth limit, and bit-exact IEEE-754 float round-tripping by default; opt-in `allowsJSON5` (`PopJSONDecoder.allowsJSON5` and `PopJSONDocument(..., allowsJSON5: true)`) runs through an isolated single-pass JSON5 1.0.0 scanner with zero impact on strict RFC 8259 hot paths.

---

## Benchmarks

Measured against [`mattt/swift-yyjson`](https://github.com/mattt/swift-yyjson) (`0.6.1`) and Apple `Foundation` using the standalone benchmark package in [`Benchmarks/`](Benchmarks/).

- **Environment**: Apple Silicon (`arm64` macOS), Swift `6.4.4`, `PopJSON 1.5.0`, Release build (`cd Benchmarks && make benchmark`)
- **Methodology**: Warmup + multi-iteration `ContinuousClock` timing, reporting median / min / p90 latency, throughput (`MB/s`), and **speedup normalized to `Foundation = 1.00×`** across every suite. Every decoder and encoder in every suite passes a strict pre-loop `==` equality check before timing begins.

---

### Part 1 — Neutral Pure-`Codable` Models (Zero `JSONValue` Required)

To prove PopJSON's real-world speedup does **not** depend on `JSONValue` or specialized `[[Double]]` fast paths, this suite benchmarks completely ordinary `Codable` business models (`NeutralProductRow` with `Int`, `String` including CJK/emoji/escapes, `Bool`, `Double`, and `String?`) and standard Swift `[String: Int]` dictionaries, with both in-order and alphabetically shuffled JSON keys.

![Neutral Pure-Codable Benchmarks](docs/benchmarks-neutral.svg)

| Workload | Method | Median | Throughput | vs Foundation |
|---|---|---:|---:|---:|
| **Single Object Decode** (`131 B`, 5,000 ops/sample) | **`PopJSONDecoder`** | **0.59 μs** | — | **3.64×** |
| | `YYJSONDecoder(.fast)` | 0.65 μs | — | 3.28× |
| | `Foundation.JSONDecoder` *(baseline)* | 2.14 μs | — | 1.00× |
| **Single Object Encode** (`131 B`, 5,000 ops/sample) | **`PopJSONEncoder`** | **0.43 μs** | — | **4.56×** |
| | `YYJSONEncoder` | 0.57 μs | — | 3.48× |
| | `Foundation.JSONEncoder` *(baseline)* | 1.98 μs | — | 1.00× |
| **10,000 Rows Decode — In-Order Keys** (`1.08 MiB`) | **`PopJSONDecoder`** | **5.51 ms** | **196.8 MB/s** | **3.05×** |
| | `YYJSONDecoder(.fast)` | 7.77 ms | 139.7 MB/s | 2.16× |
| | `Foundation.JSONDecoder` *(baseline)* | 16.80 ms | 64.6 MB/s | 1.00× |
| **10,000 Rows Decode — Shuffled Keys** (`1.08 MiB`) | **`PopJSONDecoder`** | **5.44 ms** | **199.5 MB/s** | **3.02×** |
| | `YYJSONDecoder(.fast)` | 7.75 ms | 139.9 MB/s | 2.12× |
| | `Foundation.JSONDecoder` *(baseline)* | 16.45 ms | 65.9 MB/s | 1.00× |
| **10,000 Rows Encode** (`1.08 MiB`) | **`PopJSONEncoder`** | **3.44 ms** | **315.6 MB/s** | **5.13×** |
| | `YYJSONEncoder` | 5.99 ms | 181.2 MB/s | 2.94× |
| | `Foundation.JSONEncoder` *(baseline)* | 17.63 ms | 61.5 MB/s | 1.00× |
| **10,000-Entry `[String: Int]` Decode** (`0.16 MiB`) | **`PopJSONDecoder`** | **2.65 ms** | **61.9 MB/s** | **1.73×** |
| | `Foundation.JSONDecoder` *(baseline)* | 4.59 ms | 35.8 MB/s | 1.00× |
| | `YYJSONDecoder(.fast)` | 130.55 ms | 1.3 MB/s | 0.04× |
| **10,000-Entry `[String: Int]` Encode** (`0.16 MiB`) | **`PopJSONEncoder`** | **0.83 ms** | **198.7 MB/s** | **4.85×** |
| | `Foundation.JSONEncoder` *(baseline)* | 4.01 ms | 41.0 MB/s | 1.00× |
| | `YYJSONEncoder` | 139.32 ms | 1.2 MB/s | 0.03× |

> **Zero key-order penalty & generic enum control**: Shuffling all JSON keys alphabetically produces identical decode speed (`5.51 ms` vs `5.44 ms`). On a **generic third-party recursive enum** (`[NeutralValue]` — identical in shape to `JSONValue`, renamed to completely bypass `PopJSONDecoder`'s `JSONValue` fast path and exercise full `DecodingError` + `codingPath` backtracking) across the 4.66 MiB 3,500-row payload, `PopJSONDecoder` runs in **`125.49 ms` (`1.55×` vs `Foundation`'s `194.38 ms`, and `1.25×` faster than `YYJSONDecoder`'s `157.38 ms`)**. Opting into PopJSON's built-in `JSONValue` fast path pushes that same workload from `125.49 ms` down to **`10.70 ms` (`13.69×` vs `Foundation.JSONDecoder`, `1.41×` vs `Foundation.JSONSerialization`)**.

---

### Part 2 — Official Public Fixtures (`nativejson-benchmark` + `tokenizer.json`)

Uses the exact same four public fixtures as [`swift-yyjson-benchmark`](https://github.com/mattt/swift-yyjson-benchmark): `twitter.json` (0.60 MiB), `citm_catalog.json` (1.65 MiB), `canada.json` (2.15 MiB), and HuggingFace Qwen3 `tokenizer.json` (10.89 MiB). All typed models (`TwitterFeed`, `CitmCatalog`, `CanadaGeoJSON`) are pure `Codable` structs with zero `JSONValue` fields.

![Official Public Fixtures Benchmarks](docs/benchmarks-public.svg)

#### `canada.json` (2.15 MiB — GeoJSON Float Coordinates)

| Benchmark | Method | Median (ms) | Throughput (MB/s) | vs Foundation |
|---|---|---:|---:|---:|
| **Codable Decode** (`CanadaGeoJSON`) | **`PopJSONDecoder`** | **6.53** | **328.6** | **5.43×** |
| | `Foundation.JSONDecoder` *(baseline)* | 35.48 | 60.5 | 1.00× |
| | `YYJSONDecoder(.fast)` | 56.00 | 38.3 | 0.63× |
| | `YYJSONDecoder(.lossless)` | 60.22 | 35.6 | 0.59× |
| **Codable Encode** (`CanadaGeoJSON`, 1.99 MiB) | **`PopJSONEncoder` (Ryu)** | **2.88** | **693.3** | **5.65×** |
| | `Foundation.JSONEncoder` *(baseline)* | 16.26 | 122.6 | 1.00× |
| | `YYJSONEncoder` | 55.51 | 35.9 | 0.29× |
| **Parse / Materialize** | `YYJSONDocument` *(C DOM parse only)* | 1.25 | 1,715.9 | 11.75× |
| | **`PopJSONDocument` *(pure-Swift lazy DOM)*** | **1.67** | **1,284.2** | **8.80×** |
| | **`PopJSON.DirectJSONParser` (coords cursor)** | **2.30** | **935.2** | **6.41×** |
| | **`PopJSON.JSONValue.decode`** | **5.12** | **419.0** | **2.87×** |
| | `YYJSONDocument -> JSONValue` *(materialized)* | 5.97 | 359.8 | 2.46× |
| | `Foundation.JSONSerialization` *(baseline)* | 14.70 | 146.0 | 1.00× |

#### `citm_catalog.json` (1.65 MiB — Event Catalog)

| Benchmark | Method | Median (ms) | Throughput (MB/s) | vs Foundation |
|---|---|---:|---:|---:|
| **Codable Decode** (`CitmCatalog`) | **`PopJSONDecoder`** | **4.48** | **368.0** | **2.40×** |
| | `YYJSONDecoder(.fast)` | 8.46 | 194.7 | 1.27× |
| | `Foundation.JSONDecoder` *(baseline)* | 10.74 | 153.4 | 1.00× |
| **Codable Encode** (`CitmCatalog`, 0.46 MiB) | **`PopJSONEncoder`** | **2.42** | **189.1** | **4.71×** |
| | `YYJSONEncoder` | 8.48 | 53.9 | 1.34× |
| | `Foundation.JSONEncoder` *(baseline)* | 11.39 | 40.2 | 1.00× |
| **Parse / Materialize** | `YYJSONDocument` *(C DOM parse only)* | 0.41 | 4,043.4 | 10.80× |
| | **`PopJSONDocument` *(pure-Swift lazy DOM)*** | **0.78** | **2,110.1** | **5.63×** |
| | **`PopJSON.JSONValue.decode`** | **3.46** | **476.4** | **1.27×** |
| | `YYJSONDocument -> JSONValue` *(materialized)* | 3.74 | 440.2 | 1.18× |
| | `Foundation.JSONSerialization` *(baseline)* | 4.40 | 374.5 | 1.00× |
| | `YYJSONSerialization` | 26.04 | 63.2 | 0.17× |
| **Parse + Sparse Access** *(performances/prices)* | `YYJSONDocument` (parse + access) | 0.45 | 3,659.1 | 12.53× |
| | **`PopJSONDocument` (parse + access)** | **0.78** | **2,104.7** | **7.21×** |
| | **`PopJSON.DirectJSONParser` (cursor)** | **0.83** | **1,982.4** | **6.79×** |
| | `Foundation.JSONSerialization` *(baseline)* | 5.64 | 291.9 | 1.00× |

#### `twitter.json` (0.60 MiB — Nested API Response + CJK Text)

| Benchmark | Method | Median (ms) | Throughput (MB/s) | vs Foundation |
|---|---|---:|---:|---:|
| **Codable Decode** (`TwitterFeed`) | `YYJSONDecoder(.fast)` | 0.54 | 1,116.4 | 3.51× |
| | **`PopJSONDecoder`** | **0.59** | **1,014.5** | **3.19×** |
| | `Foundation.JSONDecoder` *(baseline)* | 1.90 | 317.7 | 1.00× |
| **Codable Encode** (`TwitterFeed`, 0.12 MiB) | **`PopJSONEncoder`** | **0.21** | **566.6** | **4.03×** |
| | `YYJSONEncoder` | 0.31 | 389.6 | 2.77× |
| | `Foundation.JSONEncoder` *(baseline)* | 0.85 | 140.6 | 1.00× |
| **Parse / Materialize** | `YYJSONDocument` *(C DOM parse only)* | 0.16 | 3,806.8 | 16.65× |
| | **`PopJSONDocument` *(pure-Swift lazy DOM)*** | **0.29** | **2,060.8** | **8.83×** |
| | **`PopJSON.JSONValue.decode`** | **1.93** | **312.6** | **1.37×** |
| | `YYJSONDocument -> JSONValue` *(materialized)* | 1.98 | 304.2 | 1.33× |
| | `Foundation.JSONSerialization` *(baseline)* | 2.63 | 228.6 | 1.00× |
| | `YYJSONSerialization` | 12.64 | 47.7 | 0.21× |
| **Parse + Sparse Access** *(4 fields/status)* | `YYJSONDocument` (parse + access) | 0.20 | 3,005.0 | 20.41× |
| | **`PopJSONDocument` (parse + zero-copy utf8)** | **0.31** | **1,942.0** | **13.19×** |
| | **`PopJSON.DirectJSONParser` (cursor)** | **0.32** | **1,870.4** | **12.70×** |
| | **`PopJSONDocument` (parse + `String` access)** | **0.34** | **1,756.1** | **11.92×** |
| | `Foundation.JSONSerialization` *(baseline)* | 4.09 | 147.3 | 1.00× |
| **Parse + Format** *(2-space pretty + sorted keys)* | **`PopJSONDocument.formattedJSONData`** | **2.30** | **261.8** | **4.73×** |
| | `Foundation.JSONSerialization` *(baseline)* | 10.89 | 55.3 | 1.00× |

#### `tokenizer.json` (10.89 MiB — HuggingFace Qwen3 BPE, 151k Vocab)

| Benchmark | Method | Median (ms) | Throughput (MB/s) | vs Foundation |
|---|---|---:|---:|---:|
| **Parse / Materialize** | `YYJSONDocument` *(C DOM parse only)* | 7.43 | 1,465.6 | 9.53× |
| | **`PopJSONDocument` *(pure-Swift lazy DOM)*** | **11.58** | **941.0** | **6.12×** |
| | **`PopJSON.JSONValue.decode`** | **44.21** | **246.4** | **1.60×** |
| | `YYJSONDocument -> JSONValue` *(materialized)* | 54.52 | 199.8 | 1.30× |
| | `Foundation.JSONSerialization` *(baseline)* | 70.83 | 153.8 | 1.00× |

---

### Part 3 — JSONL & Agent / Streaming Workloads

![JSONL & Agent Workloads Benchmarks](docs/benchmarks-streaming.svg)

#### Complex JSON Array (3,500 rows, 4.66 MiB) → Generic Tree

| Method | Median (ms) | Min (ms) | P90 (ms) | Throughput (MB/s) | vs Foundation |
|---|---:|---:|---:|---:|---:|
| `YYJSONDocument` *(C DOM parse only)* | 1.32 | 1.30 | 1.42 | 3,530.9 | 111.05× |
| **`PopJSONDecoder -> [JSONValue]`** | **10.70** | **10.35** | **10.86** | **435.2** | **13.69×** |
| **`PopJSON.JSONValue.decodeArray`** | **11.02** | **10.84** | **11.08** | **422.6** | **13.29×** |
| `YYJSONDocument -> [JSONValue]` *(materialized)* | 12.87 | 12.75 | 13.00 | 361.8 | 11.38× |
| `Foundation.JSONSerialization -> [Any]` | 15.08 | 14.79 | 15.21 | 308.8 | 9.71× |
| `YYJSONSerialization -> [Any]` | 82.17 | 81.51 | 82.66 | 56.7 | 1.78× |
| `YYJSONDecoder(.fast) -> [JSONValue]` | 123.33 | 122.65 | 123.79 | 37.8 | 1.19× |
| `Foundation.JSONDecoder -> [JSONValue]` *(baseline)* | 146.46 | 146.13 | 146.91 | 31.8 | 1.00× |

*Control (generic recursive enum `[NeutralValue]`, zero `JSONValue` fast path): `PopJSONDecoder` `125.49 ms` (`1.55×`) vs `YYJSONDecoder(.fast)` `157.38 ms` (`1.24×`) vs `Foundation.JSONDecoder` `194.38 ms` (`1.00×`).*

#### JSONL Transcript (2,501 lines, 3.00 MiB) → `[JSONValue]`

| Method | Median (ms) | Min (ms) | P90 (ms) | Throughput (MB/s) | vs Foundation |
|---|---:|---:|---:|---:|---:|
| `YYJSONDocument` per-line *(C DOM parse only)* | 1.17 | 1.16 | 1.24 | 2,561.1 | 48.79× |
| **`PopJSON.JSONValue.decodeLines`** | **4.45** | **4.24** | **4.55** | **674.9** | **12.86×** |
| **`PopJSONDecoder` per-line -> `[JSONValue]`** | **4.95** | **4.79** | **5.07** | **606.7** | **11.56×** |
| `YYJSONDocument` per-line -> `[JSONValue]` | 5.93 | 5.72 | 6.06 | 505.6 | 9.63× |
| `YYJSONDecoder(.fast)` per-line -> `[JSONValue]` | 45.00 | 44.61 | 45.20 | 66.7 | 1.27× |
| `Foundation.JSONDecoder` per-line *(baseline)* | 57.16 | 56.96 | 57.49 | 52.5 | 1.00× |

#### Strongly-Typed Transcript (1,500 `BenchMessage`s, 2.79 MiB — Decode & Encode)

| Benchmark | Method | Median (ms) | Throughput (MB/s) | vs Foundation |
|---|---|---:|---:|---:|
| **Decode** | **`PopJSON.DirectJSONParser` (cursor)** | **1.97** | **1,415.3** | **14.31×** |
| | `YYJSONDocument` (manual C DOM read) | 2.61 | 1,069.0 | 10.81× |
| | **`PopJSONDecoder` (`Codable`)** | **4.09** | **681.6** | **6.89×** |
| | `YYJSONDecoder(.fast)` (`Codable`) | 17.16 | 162.3 | 1.64× |
| | `Foundation.JSONDecoder` *(baseline)* | 28.17 | 98.9 | 1.00× |
| **Encode** | **`PopJSONEncoder -> Data`** | **2.52** | **1,106.9** | **5.67×** |
| | `PopJSON.JSONValueEncoder -> JSONValue` *(AST)* | 5.76 | 483.3 | 2.48× |
| | `YYJSONEncoder -> Data` | 8.98 | 310.2 | 1.59× |
| | `Foundation.JSONEncoder -> Data` *(baseline)* | 14.28 | 195.1 | 1.00× |

> **Where `swift-yyjson` wins**: When your workload is *sparse read-only querying* (e.g., parsing `twitter.json` or `citm_catalog.json` to inspect 3–4 fields without converting the rest into Swift objects), C `yyjson`'s arena-allocated DOM (`YYJSONDocument`, 1.45–3.93 GB/s parse-only) has a clear advantage (~1.5–1.9× faster than PopJSON's pure-Swift `PopJSONDocument`, which hits **0.93–2.10 GB/s** parse-only and **1.84–2.04 GB/s** sparse access — `5.8×–12.9×` faster than `Foundation.JSONSerialization`), and `YYJSONDecoder(.fast)` also edges out `PopJSONDecoder` on `twitter.json` Codable decode (`0.55 ms` vs `0.60 ms`). Once larger Swift `Codable` models, dictionaries, float arrays, or trees are materialized or serialized, PopJSON eliminates the intermediate C DOM and Swift↔C bridging overhead — winning across every other `Codable` decode, `Codable` encode, dictionary, and tree-materialization benchmark above.

---

## Architecture & Design Principles

[Explore the decoder step by step](https://tutu-studio.github.io/PopJSON/architecture.html?lang=en) · [中文交互图解](https://tutu-studio.github.io/PopJSON/architecture.html) · [Download the HTML for offline use](https://github.com/tutu-studio/PopJSON/raw/refs/heads/main/docs/architecture.html)

PopJSON's performance comes from combining modern byte-level and numerical algorithms with Swift ABI–aware engineering across four layers:

### 1. Single-Pass Architecture (No Intermediate DOM)
- **Tree decoding (`DirectJSONParser` + `DirectJSONTree`)**: `@inlinable` generic entrypoints specialize directly into each target enum (`JSONValue` or custom domain ASTs) without allocating intermediate `Any`/DOM objects or throwing trial-and-error `DecodingError`s.
- **Cursor decoding (`DirectJSONParser`)**: Scans UTF-8 bytes in a single pass with `DirectJSONKeySlice` (zero key `String` allocations), dispatching by key byte length and inline byte comparison. Failed scalar reads (`readInt64`, `readInt`, `readDouble`, `readString`) leave the cursor atomically at the token start, enabling clean `try? parser.readInt64() ?? parser.readDouble()` fallbacks.
- **Zero-overhead streaming encoding (`PopJSONEncoder` + `RawJSONBuffer` / `DirectJSONWriter`)**: Hosts the encoding state (`RawJSONBuffer` + `UInt64` bitmask LIFO scope stack with overflow fallback past depth 64) on the stack and passes a raw pointer to ephemeral containers — zero class allocation, zero exclusivity checks, fused key + delimiter writes with speculative single-pass short-string escaping, reusable `O(1)` open-addressed key tables with deferred linear compaction and a 256 KiB memory watermark for wide-object overwrites, and zero-copy `Data(bytesNoCopy:count:deallocator:.free)` handoff.

### 2. Byte-Level Scanning & Stack-Hosted Small-Object Paths
- **SWAR 8-byte scanning + tight multibyte UTF-8 runs**: Both parser and writer inspect 8 bytes at a time via `UInt64` bitmasks with `trailingZeroBitCount` jumps to detect `< 0x20`, `"`, `\`, or non-ASCII bytes, and stay in a single tight validation loop across consecutive CJK/multibyte UTF-8 characters.
- **Zero-heap small-object decoding**: `JSONTape` is a stack-hosted struct with stack-allocated `TapeEntry` buffers (for inputs `≤ 256` bytes), a 32-slot inline lookup ring (with persistent overflow hash table for `> 32` simultaneously open wide containers), a zero-ARC parent-linked `PathNode` arena for exact `codingPath` reconstruction on error, and stack scratch buffers for escaped strings `≤ 256` bytes — performing zero heap allocations inside the decoder for small JSON payloads.
- **Zero-copy JSONL slicing (`DirectJSONLines`)**: Uses `memchr('\n')` over contiguous input bytes to yield non-owning `UnsafeRawBufferPointer` line slices while reusing a single scratch buffer across all lines.
- **Compact 12-byte Flat Tape (`JSONTapeCore` — `PopJSONDecoder` & `PopJSONDocument`)**: Scans the document once into a contiguous raw `TapeEntry` buffer (`12` bytes/token, zero padding). Every `.array` and `.object` header stores its `endIndex`, making subtree skipping `O(1)`. `PopJSONDocument` retains its own immutable UTF-8 + tape buffers behind a `Sendable` storage class (with `withExtendedLifetime` pointer guards), builds per-object open-addressed hash tables lazily for wide objects (`> 48` keys) via `Synchronization.Mutex` without thundering-herd allocation, evaluates RFC 6901 JSON Pointers with zero allocations, and feeds any subtree directly into `PopJSONDecoder` without re-scanning JSON bytes.

### 3. Swift `Codable` & ABI-Aware Optimizations
- **Per-object 16-bit Key Bloom Filter**: Uses the 2 auxiliary bytes of `.object` tape headers to store a 16-bit bloom mask of all keys present in that object (`0xFFFF` fallback whenever any key contains escapes, guaranteeing zero false negatives). Missing optional fields queried via `decodeIfPresent` return `nil` in two instructions without scanning the object.
- **Sequential Hint + Inline Key Comparison**: `.string` tape entries cache their first and last bytes; keys up to 16 bytes are compared with 1–2 unaligned `UInt32`/`UInt64` loads instead of crossing into libc `memcmp`. Each lookup advances a per-depth direct `hintPtr` so struct-ordered JSON keys match in `O(1)`.
- **Zero Hot-Path ARC, Exclusivity Checks, or Dynamic Casts**:
  - Both `JSONTape` (decoder) and `PopJSONEncodingState` (encoder) are stack-hosted structs passed via raw `UnsafeMutablePointer` to ephemeral `Codable` containers, eliminating class allocations, atomic retain/release traffic, and `swift_beginAccess`/`swift_endAccess` exclusivity checks.
  - Value unboxing branches on `TapeTag` first and uses exact metatype equality (`T.self == ...`) rather than `as` dynamic casts (`swift_dynamicCast`).
- **Pay-Only-If-Used Strategies & Zero ObjC Bridging**:
  - Rarely used options (`key*Strategy`, `nonConformingFloat*Strategy`, `.custom` closures, `userInfo`) live behind an immutable lazy box and dedicated cold keyed containers, leaving default `Codable` hot paths completely branch-free.
  - `.prettyPrinted`, `.indentationTwoSpaces`, `.sortedKeys`, and `.newlineAtEnd` run as an iterative raw-byte post-pass without building an intermediate AST, preserving `Decimal`, `Int128`/`UInt128`, `-0.0`, and string escapes verbatim.
  - Snake-case conversion, ISO-8601 calendar arithmetic (Howard Hinnant civil calendar), and strict RFC 4648 Base64 encoding/decoding are implemented in pure Swift with zero Objective-C/`NSString`/`DateFormatter` bridging for identical behavior and performance on Apple platforms and Linux.

### 4. Modern IEEE-754 Number Algorithms (Pure Swift)
- **Parsing — Single-Rounding Eisel-Lemire (`EiselLemire.swift`)**: Uses native 64×64→128-bit widening multiplication (`UInt64.multipliedFullWidth(by:)`) with a split 128-bit power-of-5 table covering exponents `-342...308`. The 99.6% fast path touches only the 5.2 KiB `pow5Hi` table (L1-cache resident) and produces bit-exact, single-rounding IEEE-754 `Double` and `Float` values with zero heap allocations, delegating only rare subnormal/overflow/midpoint boundaries to an exact fallback. Fractional and scientific-notation `Int64`/`UInt64` literals (e.g. `9007199254740993.0`, `90071992547409930e-1`) are parsed directly from exact decimal bytes without routing through `Double`.
- **Formatting — Ryu `d2s` (`RyuDouble.swift`) + Two-Digit Integer Table**: Integers format directly into a stack buffer via a 200-byte `"00"..."99"` table. Finite `Double`s format directly into the writer's raw byte buffer using a pure-Swift implementation of Ulf Adams's Ryu algorithm, producing shortest exact round-trip ASCII representations with zero `String` heap allocations.

---

## Compliance & Numerical Accuracy Verification

In addition to its built-in Swift Testing suite, PopJSON is verified against independent RFC 8259 and IEEE-754 test suites in Release builds:

| Verification Suite | Scope | Result |
|---|---|---|
| **[JSONTestSuite](https://github.com/nst/JSONTestSuite)** *(Nicolas Seriot)* | All mandatory `y_*` (95) and `n_*` (188) tests across `JSONValue`, `PopJSONDecoder`, and `DirectJSONParser.skipValue` (954 isolated process runs) | **95/95 accepted**, **188/188 rejected**, **0 crashes**, **0 timeouts** |
| **[`parse-number-fxx-test-data`](https://github.com/nigeltao/parse-number-fxx-test-data)** *(Nigel Tao — Google double-conversion, Wuffs, IBM fpgen, Lemire fast-double-parser/fast-float, FreeType, float16)* | **811,141** RFC 8259–valid numbers — `Double` (`PopJSONDecoder` & `JSONValue`) | **780,697 / 780,697 finite bit-exact (0 wrong bits, 0 false rejections)**; **30,444 / 30,444 overflows rejected** |
| **[`parse-number-fxx-test-data`](https://github.com/nigeltao/parse-number-fxx-test-data)** | **811,141** RFC 8259–valid numbers — `Float` (`PopJSONDecoder`, single-rounding) | **684,825 / 684,825 finite bit-exact (0 wrong bits, 0 false rejections)**; **126,316 / 126,316 overflows rejected** |
| **Exact 64/128-bit Integers, `Decimal` & Boundary Stress** | Large `Int64`/`UInt64`/`Int128`/`UInt128` in decimal/exponent forms (`> 2⁵³`, min/max boundaries), 200k `Float` + 100k `Decimal` `JSONValue` tree parity (including `1e120...1e165` round-trip), `-0.0` sign round-trip, 512/513 nesting depth enforcement, 1M-int arrays, 100k-key objects, 8 MiB strings, 100k-line corrupted JSONL, ~200k random float round-trips | **0 mismatches**, **0 crashes** |

---

## Why Optimize JSON Instead of Using Protobuf?

PopJSON is not a replacement for binary RPC formats when you control both endpoints (use binary protocols when you own both sides of a high-throughput wire). PopJSON exists for the vast surface area where **the wire or storage format must remain standard RFC 8259 JSON**:

- External HTTP/SSE/JSON-RPC APIs (LLM providers, MCP servers, REST webhooks) where you do not control the protocol.
- Human-readable, append-only local JSONL logs and transcripts that stay inspectable with `jq`/`rg` and resilient to partial-line corruption.
- Schemaless or rapidly evolving payloads (`JSONValue`) and zero-codegen Swift `Codable` models without `.proto` schemas or `protoc` toolchains.

---

## Usage

### Installation

Add `PopJSON` to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/tutu-studio/PopJSON.git", from: "1.5.0"),
]
```

Then depend on `"PopJSON"` in your target.

### 1. Standard `Codable`

```swift
import PopJSON

struct Event: Codable, Equatable {
    let eventID: Int
    let kind: String
    let createdAt: Date
    let tags: [String]
}

var encoder = PopJSONEncoder()
encoder.keyEncodingStrategy = .convertToSnakeCase
encoder.dateEncodingStrategy = .iso8601
encoder.outputFormatting = [.indentationTwoSpaces, .sortedKeys]

var decoder = PopJSONDecoder()
decoder.keyDecodingStrategy = .convertFromSnakeCase
decoder.dateDecodingStrategy = .iso8601

let data = try encoder.encode(
    Event(eventID: 1, kind: "ok", createdAt: Date(timeIntervalSince1970: 1_760_000_000), tags: ["swift", "json"])
)
let decoded = try decoder.decode(Event.self, from: data)
```

### 2. Read-Only Lazy DOM (`PopJSONDocument`)

```swift
import PopJSON

let doc = try PopJSONDocument(data: jsonData) // or PopJSONDocument(utf8: jsonString)

// Fast sparse reads without decoding the rest of the document
if doc["status"]?.utf8Equals("ok") == true,
   let screenName = doc[pointer: "/statuses/0/user/screen_name"]?.stringValue,
   let retweets = doc["statuses"]?[0]?["retweet_count"]?.intValue {
    print(screenName, retweets)
}

// Zero-copy UTF-8 inspection (no String allocation for unescaped strings)
let byteCount = doc["statuses"]?[0]?["text"]?.withUTF8Bytes { $0.count }

// Zero-reparse Codable decoding on any subtree with full PopJSONDecoder strategies
var decoder = PopJSONDecoder()
decoder.keyDecodingStrategy = .convertFromSnakeCase
decoder.dateDecodingStrategy = .iso8601
let payload = try doc["data"]?.decode(MyPayload.self, using: decoder)

// Lossless compact or formatted JSON serialization (preserves Decimal, Int128, -0.0, escapes)
let compactSubtree: Data? = doc["data"]?.compactJSONData()
let prettySorted: Data = doc.formattedJSONData(options: [.indentationTwoSpaces, .sortedKeys])
```

### 3. Schemaless `JSONValue` & JSONL

```swift
import PopJSON

// Single document or top-level array/object
let value = try JSONValue.decode(from: jsonData)
let rows = try JSONValue.decodeArray(from: jsonArrayData)

// Zero-copy JSONL parsing (skips empty/malformed lines)
let lines = JSONValue.decodeLines(from: jsonlData)

// Direct serialization to UTF-8 bytes
let bytes = try value.encodeDirect(sortedKeys: true)

// Custom AST target via DirectJSONTree
// Conform any enum to `DirectJSONTree` to get `decodeDirect(from:)` and `decodeDirectLines(from:)`.
```

### 4. Single-Pass Cursor API (Maximum Throughput)

```swift
import PopJSON

let coords: [(Double, Double)] = try data.withUnsafeBytes { raw in
    var scratch = DirectJSONScratch()
    return try DirectJSONParser.withRootParser(from: raw, scratch: &scratch) { parser in
        var result: [(Double, Double)] = []
        try parser.forEachArrayElement(depth: 0) { p in
            var x = 0.0, y = 0.0, idx = 0
            try p.forEachArrayElement(depth: 1) { ep in
                let v = try ep.readDouble()
                if idx == 0 { x = v } else { y = v }
                idx &+= 1
            }
            result.append((x, y))
        }
        return result
    }
}
```

### 5. In-Memory `Codable` ↔ `JSONValue`

```swift
import PopJSON

let ast = try JSONValueEncoder().encode(myCodableValue)
let roundTripped = try JSONValueDecoder().decode(MyType.self, from: ast)
```

### 6. Opt-In JSON5 (1.0.0)

```swift
import PopJSON

let json5 = """
{
  // Comments, trailing commas, unquoted keys, single quotes, hex & special floats
  name: 'PopAgent',
  maxTokens: 0x1000,
  temperature: .7,
  timeout: Infinity,
}
"""

var decoder = PopJSONDecoder()
decoder.allowsJSON5 = true
let config = try decoder.decode(Config.self, from: Data(json5.utf8))

let doc = try PopJSONDocument(utf8: json5, allowsJSON5: true)
let maxTokens = doc["maxTokens"]?.intValue // 4096
```

---

## Current Scope & Foundation Parity Notes

`PopJSONDecoder` and `PopJSONEncoder` are `Sendable`, pure-Swift, and follow a pay-only-if-used design (zero overhead on default `Codable` paths). Supported configuration options include:

- **`keyDecodingStrategy` / `keyEncodingStrategy`**: `.useDefaultKeys`, `.convertFromSnakeCase` / `.convertToSnakeCase` (pure-Swift Unicode implementation matching `Foundation`, with `Dictionary<String, Value>` keys exempt), and `.custom(@Sendable ([any CodingKey]) -> any CodingKey)`. See [Custom key paths in dictionaries](#custom-key-paths-in-dictionaries).
- **`outputFormatting`**: `.prettyPrinted` (4-space indent), `.indentationTwoSpaces` (2-space indent, implies pretty-printing), `.sortedKeys` (lexicographic by unescaped UTF-8 code units), `.escapeSlashes`, `.escapeUnicode` (`\uXXXX` / UTF-16 surrogate pairs for non-ASCII scalars), and `.newlineAtEnd`.
- **`nonConformingFloatDecodingStrategy` / `nonConformingFloatEncodingStrategy`**: `.throw` and `.convertFromString` / `.convertToString`.
- **`dateDecodingStrategy` / `dateEncodingStrategy` & `dataDecodingStrategy` / `dataEncodingStrategy`**: `.deferredToDate`, `.secondsSince1970`, `.millisecondsSince1970`, `.iso8601` (pure-Swift fast path), `.base64` (pure-Swift fast path), `.deferredToData`, and `.custom`.
- **`assumesTopLevelDictionary`** (default `false`): Set this on `PopJSONDecoder` to require an object root and accept omitted outer braces, e.g. `"id":42`. Empty input decodes as `{}`. Strict mode continues to reject trailing commas and a UTF-8 BOM. Enable `allowsJSON5` to allow both, comments and unquoted keys. This option does not reinterpret pre-parsed document nodes.
- **`allowsJSON5`** (`PopJSONDecoder.allowsJSON5` and `PopJSONDocument(..., allowsJSON5: true)`, default `false`): Opt-in JSON5 1.0.0 reading via an isolated single-pass scanner (`//` & `/* */` comments, trailing commas, single-quoted strings, line continuations, `\xHH`/`\v`/`\0`/identity escapes, unquoted ES5 Unicode identifier keys, hex integers, leading/trailing decimal points, explicit `+`, UTF-8 BOM/ES5 whitespace, and `Infinity`/`NaN`) with zero runtime cost when disabled.
- **`userInfo`**: `[CodingUserInfoKey: any Sendable]`, propagated across all containers and `superDecoder` / `superEncoder` boundaries while preserving strict Swift 6 `Sendable` conformance.

Intentional differences and out-of-scope features compared to `Foundation.JSONDecoder` / `JSONEncoder`:

- `.formatted(DateFormatter)` (non-`Sendable` / ICU `NSFormatter` dependency; use `.custom` for custom date formatting)
- Non-LIFO interleaved multi-container writes in custom `Encodable.encode(to:)` implementations (throws `EncodingError` rather than emitting invalid JSON; sequential same-type containers on the same `Encoder`, duplicate keyed writes via last-write-wins, and reopening an existing nested container for the same key merge like `Foundation.JSONEncoder` — for tight loops, hold the nested container once rather than reopening it on every iteration; top-level `Encodable`s that encode nothing throw `EncodingError.invalidValue`, while nested and synthesized empty structs emit `{}`)
- `JSONSerialization`-style Objective-C `Any`/`NSNumber` bridging
- **128-bit integers (`Int128` / `UInt128`)**: Full exact round-trip support on `PopJSONEncoder`, `PopJSONDecoder`, and `PopJSONDocument` (`int128Value` / `uint128Value`, macOS 15+ / iOS 18+); the `Double`-backed `JSONValue` AST retains IEEE-754 53-bit integer precision.
- **Duplicate object keys**: Per RFC 8259 §4, object member names should be unique; on duplicate keys (`{"a":1,"a":2}`), `PopJSONDecoder` and `PopJSONDocument` keyed lookups / `jsonValue()` deterministically resolve the first occurrence (matching `Foundation.JSONDecoder`), `PopJSONDocument.ObjectView` iteration preserves all raw members in document order, and `JSONValue.decode` retains the last occurrence (matching `Foundation.JSONSerialization`).
- **Object key matching**: Keys are matched by exact UTF-8 bytes (matching RFC 8259 §8.3, `swift-yyjson`, and `serde_json`), rather than Swift `String` Unicode canonical equivalence (NFC vs NFD).

### Custom key paths in dictionaries

For a property `catalog: [String: Item]` and JSON `{"catalog":{"sku":{"userId":123}}}`, the two `.custom` key strategies see different paths for `userId`, just as they do in Foundation.

- **Encoding** sees `["sku", "userId"]`. The dictionary entry replaces the field name or array index immediately introducing the dictionary. Earlier ancestors stay in the path.
- **Decoding** sees `["catalog", "sku", "userId"]`. The parent field retains the model’s concrete `CodingKeys` type, so the callback can match it by type.

PopJSON shortens the path only for the key encoding callback. Custom date encoders and encoding errors keep the full path, including `catalog`, even where Foundation omits it.

If you’re upgrading from PopJSON 1.6.0 and your encoding rule checks for `catalog` in the path, verify the field names it emits. The dictionary key `sku` itself bypasses both transforms.

---

## Running Tests & Benchmarks

```sh
# Unit tests (RFC 8259 validation, Codable parity, 10,000-float Eisel-Lemire & Ryu round-trips)
swift test

# Release benchmark suite vs mattt/swift-yyjson and Foundation
# (downloads twitter.json, citm_catalog.json, canada.json, tokenizer.json automatically)
cd Benchmarks && make benchmark
```

---

## License

PopJSON is released under the [MIT License](LICENSE). Copyright © 2026 [Tutu Studio](https://popagent.ai).
