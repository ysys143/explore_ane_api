# Explore ANE API — Apple Neural Engine 내부 API 독립 탐색

> **환경:** Apple M3 Max · macOS 15.x (Sequoia / Darwin 25.x) · arm64e
> **방법론:** 시스템 관찰 → 심볼 추출 → 직접 API 호출 (bottom-up)
> **규칙:** 기존 구현 코드 참조 없이, 관찰 결과만으로 독립 탐색 후 교차 검증

---

## 프로젝트 의의

### 1. 독립적 재발견 (Independent Rediscovery)

이 프로젝트는 기존 ANE 관련 연구를 참조하지 않고, 시스템 동작 관찰만으로 Apple Neural Engine의 내부 구조를 독립적으로 발견하는 것을 목표로 한다. 발견 과정 자체가 리버스 엔지니어링 방법론의 검증이다.

CoreML 모델 실행 → 로드된 라이브러리 추적 → 심볼 추출 → 런타임 덤프 → 직접 API 호출 순서로 진행했으며, 각 단계의 결론은 직접적인 시스템 관찰 결과에 근거한다.

### 2. 발견 과정의 재현 가능성

단순히 "이런 API가 있다"를 기록하는 것이 아니라 "이렇게 찾았다"를 단계별로 기록한다. 이 방법론은 다른 비공개 하드웨어 가속기(GPU, ISP, Secure Enclave 등) 분석에도 그대로 적용할 수 있다.

### 3. 기존 연구와의 교차 검증

Stage 3 완료 후 [maderix/ANE](https://github.com/maderix/ANE) 프로젝트와 비교하여 독립적으로 도달한 결론의 정확성을 검증했다. 동시에 maderix가 문서화하지 않은 새로운 발견을 추가했다.

### 4. 실용적 기여

ANE 하드웨어 제약 (최소 spatial 차원 ≥ 16), C 레벨 API ABI, CPU vs ANE 성능 크로스오버 포인트 등 기존에 공개되지 않은 실용적 정보를 제공한다.

---

## 탐색 단계

### Stage 1 — 하드웨어 사용 환경 생성 및 관찰

CoreML로 최소 모델을 실행하면서 로드되는 라이브러리를 추적했다.

- `DYLD_PRINT_LIBRARIES`로 CoreML 실행 중 로드되는 전체 dylib/framework 목록 수집
- 49개 ANE 후보 프레임워크 발견
- `dtruss`로 시스템 콜 패턴 분석

**주요 산출물:** `stage1/results/ane_candidates.txt`, `stage1/results/ane_libs.txt`
**도구:** `stage1/src/ane_runner.m`, `stage1/scripts/`

---

### Stage 2 — 프레임워크 내부 정적 분석

후보 프레임워크 바이너리에서 심볼, 클래스, 문자열을 추출하고 분류했다.

- dyld shared cache에서 `nm` / `otool`로 심볼 추출 (488개+)
- ObjC runtime dump로 136개 ANE 관련 클래스의 메서드 시그니처 확인
- 핵심 프레임워크 3개 확정: `AppleNeuralEngine.framework`, `ANECompiler.framework`, `ANEServices.framework`

**발견한 심볼:**

| 프레임워크 | 추출 심볼 수 | 주요 내용 |
|---|---|---|
| AppleNeuralEngine | 42 | `_ANEInMemoryModel`, `_ANERequest`, `_ANEIOSurfaceObject` 등 ObjC 클래스 34개 |
| ANECompiler | 137 | 레이어별 C 서술자 초기화 함수 (conv, matmul, softmax, SDPA 등) |
| ANEServices | 46 | C 레벨 디바이스/프로그램 라이프사이클 함수 |
| ANECompilerService | 79 | XPC 기반 컴파일 서비스, MIL/MLIR/CoreML 모델 타입 키 |

**주요 산출물:** `stage2/results/symbol_categories.txt`, `stage2/output/runtime_dump_output.txt`
**도구:** `stage2/scripts/`, `stage2/runtime_dump/runtime_dump.m`

---

### Stage 3 — 동적 검증 및 직접 API 호출

4개 실험으로 정적 분석 결과를 동적으로 검증하고, maderix가 탐색하지 않은 C 레벨 API를 직접 탐색했다.

| 실험 | 방법 | 결과 |
|------|------|------|
| 1: lldb 동적 추적 | lldb Python 스크립트로 16개 브레이크포인트 구성 | 준비 완료 |
| 2: Private API 직접 호출 | CoreML 없이 `_ANEInMemoryModel` 전체 파이프라인 | **성공** (추론 0.54–0.76 ms) |
| 3: ANEServices C API 프로브 | `dlsym`으로 45개 심볼 해석, `fork()` 기반 ABI 탐색 | **성공** (45/45 해석) |
| 4: IOSurface 데이터 흐름 | IOSurface 레이아웃 검증 + `_ANEIOSurfaceObject` 런타임 분석 | **성공** |

**Stage 3 주요 타이밍 (실험 2, M3 Max):**

```
dlopen AppleNeuralEngine.framework : 0.11 ms
_ANEInMemoryModel 생성             : 0.51 ms
compileWithQoS: (캐시 미스)        : 295.57 ms
loadWithQoS:                       : 42.94 ms
evaluateWithQoS: (64ch conv)       : 0.76 ms
```

---

## 독자적 발견

maderix/ANE 프로젝트가 문서화하지 않은 발견:

| # | 발견 | 의미 |
|---|---|---|
| 1 | **ANE 최소 spatial 차원 ≥ 16** | 컴파일·로드는 성공하지만 sp < 16에서 추론 시 `status=0x1d` (statusType=0x9) 오류 발생 |
| 2 | **`ANEServicesDeviceOpen` 단일 `void**` 인자** | 추가 인자(flags, config) 전달 시 즉시 SIGSEGV. C 레벨 ABI 최초 문서화 |
| 3 | **ANE 하드웨어 스레드 flavor = 3종** | `ZinComputeProgramGetANEThreadFlavorCount(NULL)` → 3 (하드웨어 상수) |
| 4 | **`_ANEIOSurfaceObject` 숨겨진 factory 메서드 3개** | `+createIOSurfaceWithWidth:pixel_size:height:bytesPerElement:` 등 ANE 측 직접 surface 생성 가능 |
| 5 | **IOSurface 32 KiB 정렬** | 베이스 주소가 32768 byte 정렬 (페이지 크기 16384의 2배). ANE DMA 최적화 추정 |
| 6 | **CPU vs ANE 크로스오버: ch ≈ 2048** | ch < 2048에서 CPU가 최대 18.7배 빠름. ch ≥ 2048에서 ANE가 최대 4.4배 빠름 |

---

## maderix/ANE와의 비교

| 영역 | maderix/ANE | 이 프로젝트 |
|---|---|---|
| 접근 방식 | ObjC Private API (top-down) | 시스템 관찰 → 심볼 추출 → API 호출 (bottom-up) |
| ObjC 레벨 API | 완전히 문서화 | 독립 검증 완료 |
| C 레벨 API (ANEServices) | 탐색하지 않음 | 45개 함수 해석, ABI 프로브 완료 |
| MIL 프로그램 형식 규칙 | 암묵적 사용 | 필수 규칙 명시적 문서화 (버전, 태그, 상수 구문 등) |
| 하드웨어 제약 | 부분적 | 최소 spatial 차원, 메모리 정렬 수치 확인 |
| 성능 벤치마크 | ANE 단독 | CPU vs ANE 직접 비교 + 크로스오버 포인트 |
| Weight blob 형식 | 사용하지만 미문서화 | 바이트 레벨 레이아웃 (헤더 오프셋, 매직 넘버) 문서화 |

### 추상화 레벨 구조

```
[Level 3]  CoreML (MLModel)                  ← 공개 API
[Level 2]  _ANEInMemoryModel                 ← maderix + 이 프로젝트 Stage 3 실험 2
[Level 1]  ANEServices C API                 ← 이 프로젝트 Stage 3 실험 3
[Level 0]  IOKit / 커널 드라이버              ← _ANEDeviceController 레벨
```

Level 1 진입에 성공했으나 `ANEServicesDeviceOpen`은 `com.apple.ane.iokit-user-access` entitlement가 없으면 return=2(실패)를 반환한다.

---

## 성능 벤치마크

`[ch × ch] × [ch × 64]` conv 연산, CPU(Apple Accelerate AMX cblas_sgemm) vs ANE(Private API 직접 호출), 100회 반복.

| ch | CPU (ms) | ANE (ms) | 승자 | 배수 | ANE GFLOPS |
|---|---|---|---|---|---|
| 256 | 0.010 | 0.187 | CPU | 18.7x | 44.9 |
| 512 | 0.042 | 0.199 | CPU | 4.7x | 168.5 |
| 1024 | 0.167 | 0.244 | CPU | 1.5x | 551.1 |
| **2048** | **0.418** | **0.316** | **ANE** | 1.3x | 1,698.7 |
| **4096** | **2.666** | **0.611** | **ANE** | 4.4x | **3,512.4** |

- **크로스오버 포인트:** ch ≈ 1500–2048
- **ANE 피크 처리량:** ~3.5 TFLOPS (ch=4096) — Apple 공식 스펙에 근접
- **ANE 고정 오버헤드:** ~0.15–0.19 ms (XPC를 통한 `aned` 데몬 통신 비용)

LLM 추론의 attention/FFN 레이어(보통 ch ≥ 4096)는 ANE 가속에 적합하다.

---

## 디렉토리 구조

```
explore_ane_api/
├── stage1/                 # 하드웨어 환경 생성 + dylib 추적
│   ├── src/                # CoreML 실행 프로그램 (ane_runner.m)
│   ├── model/              # 테스트용 CoreML 모델
│   ├── scripts/            # DYLD 추적, dtruss 실행 스크립트
│   ├── output/             # 로드된 라이브러리 원시 출력
│   └── results/            # 분류된 ANE 후보 목록
├── stage2/                 # 프레임워크 정적 분석
│   ├── runtime_dump/       # ObjC 런타임 덤프 소스
│   ├── scripts/            # 심볼 추출, 분류 스크립트
│   ├── output/             # 프레임워크별 심볼/클래스/문자열 추출 결과
│   └── results/            # 분류된 심볼 카테고리, 하드웨어 후보 목록
├── stage3/                 # 동적 검증 + 직접 API 호출
│   ├── experiments/
│   │   ├── exp1_lldb_trace/    # lldb Python 브레이크포인트 트레이서
│   │   ├── exp2_direct_api/    # Private API 직접 호출 (CoreML 없이 ANE 추론)
│   │   ├── exp3_ane_services/  # ANEServices C API 프로브
│   │   └── exp4_iosurface/     # IOSurface 데이터 흐름 분석
│   ├── output/             # lldb 트레이스 원시 출력
│   └── results/            # 벤치마크, C API 목록, 실행 로그
├── reference/
│   └── maderix_ANE/        # maderix/ANE (비교 검증 참조용, Stage 3 이후 참조)
├── docs/
│   ├── stage1_2_report.md       # Stage 1-2 정적 분석 상세 보고서
│   ├── stage3_results.md        # Stage 3 실험 결과 상세 보고서
│   └── comparison_with_maderix.md # maderix/ANE와의 심층 비교 분석
└── prd.md                  # 프로젝트 요구사항 및 규칙
```

---

## 실행 환경

| 항목 | 요구사항 |
|---|---|
| 하드웨어 | Apple Silicon (M1/M2/M3/M4 계열) |
| OS | macOS 15.x (Sequoia) |
| 도구 | Xcode Command Line Tools (`clang`, `xcrun`, `nm`, `otool`) |
| SIP | 비활성화 불필요 (Private framework `dlopen` 가능) |
| Entitlement | Stage 3 실험 2–4는 일반 서명으로 동작. Level 1 C API 완전 접근에는 `com.apple.ane.iokit-user-access` 필요 |

---

## 빌드 및 실행

### Stage 1: CoreML 실행 환경 구성

```bash
# CoreML 모델 생성 (Python)
cd stage1/model
python3 generate_model.py

# ANE 실행 프로그램 빌드 및 실행
bash stage1/src/build.sh
bash stage1/scripts/run_with_dylib_trace.sh
```

### Stage 2: 정적 분석

```bash
# 심볼 추출
bash stage2/scripts/extract_all_symbols.sh

# ObjC 런타임 덤프
bash stage2/runtime_dump/build.sh
./stage2/runtime_dump/runtime_dump > stage2/output/runtime_dump_output.txt

# 심볼 분류
python3 stage2/scripts/categorize_symbols.py
```

### Stage 3: 직접 API 호출

```bash
# 실험 2: CoreML 없이 ANE 직접 추론
bash stage3/experiments/exp2_direct_api/build.sh
./stage3/experiments/exp2_direct_api/ane_direct_call

# 실험 3: ANEServices C API 프로브
bash stage3/experiments/exp3_ane_services/build.sh
./stage3/experiments/exp3_ane_services/ane_services_probe

# 실험 4: IOSurface 데이터 흐름 분석
bash stage3/experiments/exp4_iosurface/build.sh
./stage3/experiments/exp4_iosurface/iosurface_observer

# 실험 1: lldb 동적 추적 (준비 완료, 실행 대기)
bash stage3/experiments/exp1_lldb_trace/trace_ane_calls.sh
```

### 결과 확인

```bash
# Stage 3 실험 결과 요약
cat stage3/results/direct_api_test.txt      # ANE 직접 추론 타이밍
cat stage3/results/ane_services_api.txt     # 45개 C 심볼 주소 + ABI 탐색 결과
cat stage3/results/cpu_vs_ane_benchmark.txt # CPU vs ANE 벤치마크
cat stage3/results/iosurface_layout.txt     # IOSurface 레이아웃 검증
```

---

## ANE 실행 파이프라인 요약

CoreML 없이 ANE에서 직접 추론하는 최소 호출 시퀀스 (실험 2에서 검증):

```
1. dlopen("AppleNeuralEngine.framework")
2. NSClassFromString으로 4개 private 클래스 해석
   - _ANEInMemoryModelDescriptor
   - _ANEInMemoryModel
   - _ANERequest
   - _ANEIOSurfaceObject
3. [_ANEInMemoryModelDescriptor modelWithMILText:weights:optionsPlist:]
4. [_ANEInMemoryModel inMemoryModelWithDescriptor:]
   → hexStringIdentifier 기반 임시 디렉토리에 model.mil + weights/ 저장 필요
5. [model compileWithQoS:21 options:@{} error:]
6. [model loadWithQoS:21 options:@{} error:]
7. IOSurfaceCreate + [_ANEIOSurfaceObject objectWithIOSurface:]
8. [_ANERequest requestWithInputs:inputIndices:outputs:outputIndices:
                weightsBuffer:perfStats:procedureIndex:]
9. (반복) IOSurfaceLock → memcpy(입력) → IOSurfaceUnlock
          [model evaluateWithQoS:21 options:@{} request:error:]
          IOSurfaceLock → memcpy(출력) → IOSurfaceUnlock
10. [model unloadWithQoS:21 error:]
```

**MIL 형식 핵심 규칙:**

| 항목 | 값 |
|---|---|
| program 버전 | `1.3` |
| func 태그 | `<ios18>` |
| 최소 spatial 차원 | S ≥ 16 |
| weight blob offset | `64` (청크 헤더 시작) |
| QoS 파라미터 | `21` |

---

## 참고

- [maderix/ANE](https://github.com/maderix/ANE) — ObjC 레벨 ANE 접근 구현 (비교 검증 참조, Stage 3 완료 후 참조)
- 상세 분석: [`docs/stage1_2_report.md`](docs/stage1_2_report.md), [`docs/stage3_results.md`](docs/stage3_results.md), [`docs/comparison_with_maderix.md`](docs/comparison_with_maderix.md)

이 프로젝트는 교육 및 연구 목적으로 Apple의 비공개 API를 사용한다. Apple Silicon macOS 환경 전용이며, OS 업데이트에 따라 내부 API가 변경될 수 있다.

---

## 라이선스

MIT
