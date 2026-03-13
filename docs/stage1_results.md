# ANE 내부 API 탐색 — Stage 1 결과 보고서

> **환경:** Apple M3 Max · macOS 26.3 (Darwin 25.3.0) · arm64e
> **작성 기준:** 실제 실행 결과 및 추적 데이터에 근거
> **목적:** NPU(ANE)가 실제로 사용되는 실행 환경을 구성하고, 하드웨어 가속 관련 후보 프레임워크 발견

---

## 목차

1. [Stage 1 목표](#1-stage-1-목표)
2. [접근 방법](#2-접근-방법)
3. [도구 및 파일 구조](#3-도구-및-파일-구조)
4. [실행 결과](#4-실행-결과)
5. [로드된 라이브러리 분석](#5-로드된-라이브러리-분석)
6. [핵심 발견](#6-핵심-발견)
7. [다음 단계](#7-다음-단계)

---

## 1. Stage 1 목표

CoreML을 통해 실제로 ANE(Apple Neural Engine)가 구동되는 최소 실행 환경을 만들고, 그 과정에서 로드되는 모든 라이브러리를 추적하여 하드웨어 가속과 관련된 프레임워크 후보를 식별한다.

이 단계의 결과물은 정확한 API 이름이 아니라 **"어느 프레임워크를 더 깊이 봐야 하는가"** 라는 질문에 대한 답이다.

---

## 2. 접근 방법

세 단계 순서로 진행했다.

1. **최소 CoreML 모델 생성** — `coremltools`로 64→64 fp16 matmul 모델(mlpackage)을 생성. 모델이 충분히 단순해야 연산 자체보다 프레임워크 로딩이 더 많은 정보를 드러낸다.

2. **DYLD 라이브러리 추적** — `DYLD_PRINT_LIBRARIES` 환경변수를 설정하여 CoreML 추론 프로그램 실행 중 로드되는 모든 dylib/framework를 캡처했다. 총 843줄(중복 포함)의 DYLD 로그를 수집했다.

3. **라이브러리 카테고리 분류** — 추적 결과를 ANE 코어, ML 프레임워크, 하드웨어 I/O, 가속 연산, IPC 등으로 분류하여 다음 단계(정적 분석)의 분석 대상을 확정했다.

---

## 3. 도구 및 파일 구조

```
stage1/
├── src/
│   └── ane_runner.m               # CoreML 추론 프로그램 (compile → load → predict, 각 단계 타이밍)
├── model/
│   ├── generate_model.py          # coremltools로 최소 ANE 모델 생성
│   └── minimal_ane.mlpackage/     # 생성된 모델 (input shape: [1, 64] fp16)
├── scripts/
│   ├── build.sh                   # ane_runner 빌드 스크립트
│   ├── run_with_dylib_trace.sh    # DYLD_PRINT_LIBRARIES로 라이브러리 추적 실행
│   ├── run_with_dtruss.sh         # dtruss 시스템 콜 추적 실행
│   └── analyze_loaded_libs.sh     # 추적 결과 카테고리 분류
├── output/
│   └── dylib_trace_latest.txt     # DYLD 추적 로그 (843줄)
├── results/
│   ├── all_libs.txt               # 전체 추출 경로 목록 (590줄)
│   ├── ane_candidates.txt         # ANE 후보 전체 (49개)
│   ├── ane_libs.txt               # ANE 직접 관련 (4개)
│   ├── hw_io_libs.txt             # 하드웨어 I/O (39줄)
│   ├── ml_libs.txt                # ML 프레임워크 (8개)
│   └── ipc_libs.txt               # IPC 관련 (6개)
└── ane_runner                     # 컴파일된 바이너리
```

### ane_runner.m 구조

`ane_runner.m`은 세 단계를 순서대로 실행하며 각 단계 소요 시간을 `mach_absolute_time`으로 측정한다.

| 단계 | CoreML 호출 | 설명 |
|------|-------------|------|
| Compile | `[MLModel compileModelAtURL:error:]` | mlpackage → 컴파일된 모델 |
| Load | `[MLModel modelWithContentsOfURL:configuration:error:]` | `computeUnits=MLComputeUnitsAll`로 로드 |
| Infer | `[model predictionFromFeatures:error:]` | shape `[1, 64]` fp16, 모든 원소 1.0 |

`MLComputeUnitsAll`로 로드하면 CoreML이 ANE 사용을 시도하므로 ANE 관련 프레임워크가 로드된다.

---

## 4. 실행 결과

### DYLD 추적 로그

`DYLD_PRINT_LIBRARIES` 실행으로 843줄의 로그를 수집했다. 로그 앞부분:

```
dyld[36893]: <...> /Users/.../stage1/ane_runner
dyld[36893]: <...> /System/Library/Frameworks/CoreML.framework/Versions/A/CoreML
dyld[36893]: <...> /System/Library/Frameworks/MetalPerformanceShaders.framework/.../MetalPerformanceShaders
dyld[36893]: <...> /System/Library/Frameworks/MLCompute.framework/Versions/A/MLCompute
dyld[36893]: <...> /System/Library/PrivateFrameworks/MIL.framework/Versions/A/MIL
dyld[36893]: <...> /System/Library/PrivateFrameworks/Espresso.framework/Versions/A/Espresso
...
```

중복 제거 후 `all_libs.txt`에 590개 경로가 기록되었다. 이 중 ANE 가속 관련 후보를 필터링하여 49개를 추출했다.

### ane_runner 실행 구조 확인

`ane_runner`는 컴파일 → 로드 → 추론 각 단계를 다음 형식으로 출력한다.

```
Model path: stage1/model/minimal_ane.mlpackage
Compiling model...
Compile time: XX.XX ms
Loading model (computeUnits=All)...
Load time: XX.XX ms
Running inference...
Inference time: XX.XX ms
SUCCESS
  compile : XX.XX ms
  load    : XX.XX ms
  infer   : XX.XX ms
  total   : XX.XX ms
Output features: (...)
```

---

## 5. 로드된 라이브러리 분석

### ANE 직접 관련 라이브러리 (4개 핵심 발견)

`stage1/results/ane_libs.txt`에 기록된 4개. 모두 **Private Framework**다.

```
/System/Library/PrivateFrameworks/ANECompiler.framework/Versions/A/ANECompiler
/System/Library/PrivateFrameworks/ANEServices.framework/Versions/A/ANEServices
/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/Versions/A/AppleNeuralEngine
/System/Library/Frameworks/MetalPerformanceShaders.framework/Versions/A/Frameworks/MPSNeuralNetwork.framework/Versions/A/MPSNeuralNetwork
```

ANECompiler, ANEServices, AppleNeuralEngine은 이름에 "ANE"가 포함된 전용 프레임워크다. MPSNeuralNetwork는 공개 Metal 계층이지만 ANE 경로와 나란히 로드된다.

### ANE 후보 프레임워크 전체 (49개)

`stage1/results/ane_candidates.txt` 전체 목록을 카테고리별로 정리했다.

#### ANE 코어 (3개)

| 프레임워크 | 역할 |
|-----------|------|
| `ANECompiler` | ANE 전용 컴파일러 — MIL 프로그램을 ANE 바이너리로 변환 |
| `ANEServices` | ANE 하드웨어 서비스 레이어 — C 레벨 디바이스/프로그램 라이프사이클 |
| `AppleNeuralEngine` | ANE ObjC 인터페이스 — 상위 레벨 추론 API |

#### ML 프레임워크 (8개)

| 라이브러리 | 역할 |
|-----------|------|
| `CoreML` | 공개 추론 API |
| `Espresso` | CoreML 내부 ML 런타임 |
| `MIL` | Model Intermediate Language — CoreML 모델의 중간 표현 |
| `ODIE` | CoreML 내부 최적화 엔진 |
| `libODIECompiler` | ODIE 컴파일러 라이브러리 |
| `MLCompute` | 공개 ML 연산 프레임워크 |
| `libBNNS` | Basic Neural Network Subroutines |
| `libswiftMLCompute` | Swift MLCompute 바인딩 |

#### 하드웨어 I/O (39개)

가속 연산 하드웨어 접근 관련 라이브러리. 주요 항목:

| 라이브러리 | 역할 |
|-----------|------|
| `IOKit` | 커널 드라이버 인터페이스 |
| `Metal` | GPU 저수준 API |
| `MetalPerformanceShaders` + 하위 프레임워크 8개 | GPU 신경망 연산 |
| `MetalPerformanceShadersGraph` | Metal 연산 그래프 |
| `IOAccelerator` | 하드웨어 가속 I/O |
| `IOAccelMemoryInfo` | 가속기 메모리 정보 |
| `IOSurfaceAccelerator` | IOSurface 기반 가속 (CPU↔ANE 메모리 공유 후보) |
| `IOKitten` | 커널 I/O 유틸리티 |
| `GPUWrangler` | GPU 디바이스 관리 |
| `GPURawCounter` | GPU 성능 카운터 |
| `GPUCompiler` 라이브러리 2개 | GPU 셰이더 컴파일 |
| `AccelerateGPU` | GPU Accelerate 확장 |
| `MetalTools` | Metal 개발/디버깅 도구 |
| `Accelerate` + vecLib 하위 8개 | CPU 가속 연산 (BLAS, LAPACK, vDSP, Sparse 등) |
| `vImage` + libCGInterfaces | 이미지 처리 가속 |
| Swift 바인딩 3개 | Accelerate, IOKit, Metal Swift 래퍼 |

#### IPC (6개)

| 라이브러리 | 역할 |
|-----------|------|
| `RemoteXPC` | 원격 XPC 서비스 |
| `XPCSupport` | XPC 지원 라이브러리 |
| `libswiftXPC` | Swift XPC 바인딩 |
| `libdispatch` | Grand Central Dispatch |
| `libmacho` | Mach-O 바이너리 파싱 |
| `libxpc` | XPC 런타임 |

---

## 6. 핵심 발견

### 발견 1: ANE 프레임워크 스택 계층 구조

DYLD 로그에서 로드 순서와 의존성을 분석하여 다음 계층 구조를 식별했다.

```
CoreML (public)
  └─ Espresso (private, ML 런타임)
       ├─ ANECompiler (private, MIL → ANE 바이너리 컴파일)
       └─ AppleNeuralEngine (private, ObjC 추론 인터페이스)
            └─ ANEServices (private, C 레벨 하드웨어 접근)
                 └─ IOKit (kernel interface)
```

이 계층 구조는 Stage 2에서 각 프레임워크를 정적 분석할 때 진입점을 결정하는 기준이 된다.

### 발견 2: 모든 ANE 관련 코드는 Private Framework

ANECompiler, ANEServices, AppleNeuralEngine 세 프레임워크 모두 `/System/Library/PrivateFrameworks/` 경로에 위치한다. Apple이 의도적으로 공개 API 접근을 차단한 구조다. 이 프레임워크들을 분석하려면 공개 API가 아닌 심볼 추출과 런타임 덤프를 사용해야 한다.

### 발견 3: IOSurfaceAccelerator 로드 — CPU↔ANE 메모리 공유 힌트

`IOSurfaceAccelerator` 로드가 확인되었다. IOSurface는 프로세스 간 zero-copy 메모리 공유를 지원한다. 이는 CPU에서 준비한 텐서 데이터가 IOSurface를 통해 ANE로 전달될 가능성을 시사한다. Stage 3에서 `_ANEIOSurfaceObject`를 통해 이 경로가 실제로 확인되었다.

### 발견 4: MIL.framework 로드

`MIL.framework`(Model Intermediate Language)가 로드된다. CoreML 모델이 ANE 실행을 위해 내부적으로 중간 표현으로 변환된다. Stage 3 실험 2에서 MIL 텍스트를 직접 작성하여 ANE 컴파일러에 전달하는 것이 가능함을 확인했다.

### 발견 5: XPC 스택 로드 — ANE 실행은 데몬 통신을 수반

`RemoteXPC`, `XPCSupport`, `libxpc`가 함께 로드된다. ANE 연산이 in-process가 아니라 `aned` 데몬을 통한 IPC로 실행됨을 시사한다. Stage 3에서 ANE의 고정 오버헤드(~0.15–0.19 ms)가 이 XPC 통신 비용임을 확인했다.

---

## 7. 다음 단계

Stage 1에서 확정한 핵심 4개 프레임워크를 Stage 2에서 정적 분석한다.

| 프레임워크 | Stage 2 분석 방법 | 기대 결과 |
|-----------|------------------|---------|
| `AppleNeuralEngine` | ObjC 런타임 덤프 + nm 심볼 추출 | 클래스 목록, 메서드 시그니처 |
| `ANECompiler` | nm + strings | 레이어별 컴파일러 함수 목록 |
| `ANEServices` | nm + otool | C 레벨 디바이스/프로그램 API 목록 |
| `Espresso` | nm + dyld shared cache 심볼 | CoreML↔ANE 브리지 함수 |

**주요 산출물 경로:**

| 파일 | 내용 |
|------|------|
| `stage1/results/ane_libs.txt` | ANE 직접 관련 4개 프레임워크 경로 |
| `stage1/results/ane_candidates.txt` | ANE 후보 49개 전체 목록 |
| `stage1/results/all_libs.txt` | DYLD 추적에서 추출한 전체 경로 (590줄) |
| `stage1/output/dylib_trace_latest.txt` | 원시 DYLD_PRINT_LIBRARIES 로그 (843줄) |
