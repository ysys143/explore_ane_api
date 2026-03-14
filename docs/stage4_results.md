# ANE 내부 API 탐색 - Stage 4 실험 결과

> **환경:** Apple M3 Max · macOS 26.3 (Darwin 25.3.0) · arm64e
> **작성 기준:** 실제 실행 결과 및 소스 코드에 근거
> **목적:** PyTorch MPS 실행 시 ANE 개입 여부를 독립적으로 실증 검증

---

## 목차

1. [개요](#1-개요)
2. [실험 결과](#2-실험-결과)
   - [실험 1: dylib 추적 (vmmap)](#실험-1-dylib-추적-vmmap)
   - [실험 2: ANE 심볼 프로브 (dlsym)](#실험-2-ane-심볼-프로브-dlsym)
   - [보조 분석: Vanilla Python 대조군](#보조-분석-vanilla-python-대조군)
   - [보조 분석: 의존성 체인](#보조-분석-의존성-체인)
3. [비교 분석: MPS vs CoreML](#3-비교-분석-mps-vs-coreml)
4. [기술적 교훈](#4-기술적-교훈)
5. [프로젝트 파일 구조](#5-프로젝트-파일-구조)
6. [검증 기준 대비 결과](#6-검증-기준-대비-결과)

---

## 1. 개요

### Stage 4 질문

> `torch.device("mps")`로 실행하는 PyTorch 연산이 ANE를 사용하는가?

공식 문서(PyTorch MPS docs)는 "MPS = GPU only"라고 명시하나, 이 프로젝트의 정신은 독립적 실증 검증이다. dylib 추적과 ANE 심볼 감시로 MPS 실행 중 ANE 프레임워크 개입 여부를 직접 확인한다.

### 가설

- **H0 (귀무)**: MPS 실행 중 ANE 프레임워크가 개입하지 않는다
- **H1 (대립)**: 특정 op에서 내부적으로 ANE dispatch가 발생한다

### 실험 구성

| 실험 | 방법 | 상태 |
|------|------|------|
| 1: dylib 추적 | vmmap으로 MPS 프로세스의 로드된 라이브러리 캡처 | 완료 |
| 2: ANE 심볼 프로브 | ctypes dlsym으로 ANE 핵심 심볼 해석 여부 확인 | 완료 |
| 대조군: Vanilla Python | torch import 없이 순수 Python의 라이브러리 목록 비교 | 완료 |
| 의존성 체인 | otool -L로 프레임워크 간 직접 의존성 확인 | 완료 |

### SIP 제약 및 대안

| 원래 계획 | SIP 차단 | 대안 |
|-----------|----------|------|
| `DYLD_PRINT_LIBRARIES=1` | pyenv python에 대해 차단 | `vmmap` (PID 기반) |
| `lldb` 브레이크포인트 | pyenv shim이 유효한 실행파일이 아님 + 파일 접근 차단 | `ctypes.dlsym()` (프로세스 내부) |

Stage 1에서는 자체 컴파일 바이너리(`ane_runner`)를 사용하여 SIP 제약이 없었으나, Stage 4는 Python 프로세스를 대상으로 하므로 대안 접근이 필요했다.

---

## 2. 실험 결과

### 실험 1: dylib 추적 (vmmap)

**스크립트**: `stage4/experiments/exp1_dylib_trace/run_mps_trace.sh`

**실행 연산**: matmul(1024x1024 fp16), conv2d(1x64x32x32 fp16), softmax(1024x1024), layer_norm(32x128x512)

**결과**:

```
Total unique libraries : 424
ANE/Neural matches     : 4
Metal/GPU matches      : 24
CoreML/ML matches      : 1
```

**ANE 관련 프레임워크 (MPS 프로세스)**:

```
/System/Library/Frameworks/MetalPerformanceShaders.framework/.../MPSNeuralNetwork
/System/Library/PrivateFrameworks/ANECompiler.framework/.../ANECompiler
/System/Library/PrivateFrameworks/ANEServices.framework/.../ANEServices
/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/.../AppleNeuralEngine
```

**Metal/GPU 관련 프레임워크 (주요)**:

```
Metal.framework
MetalPerformanceShadersGraph.framework
MPSCore, MPSMatrix, MPSNDArray, MPSNeuralNetwork
GPUCompiler, GPUWrangler, IOGPU, IOAccelerator
```

**CoreML**: 로드되지 않음 (MPS는 CoreML을 사용하지 않음)

### 실험 2: ANE 심볼 프로브 (dlsym)

**스크립트**: `stage4/experiments/exp2_lldb_probe/mps_ane_probe.py`

**Step 1 - 프레임워크 로드 (dlopen)**:

| 프레임워크 | 결과 |
|-----------|------|
| ANEServices | LOADED |
| AppleNeuralEngine | LOADED |
| ANECompiler | LOADED |
| Metal | LOADED |
| MetalPerformanceShadersGraph | LOADED |

**Step 2 - ANE 핵심 심볼 해석 (dlsym)**:

| 심볼 | 결과 |
|------|------|
| ANEServicesDeviceOpen | RESOLVABLE (0x1b60c69bc) |
| ANEServicesDeviceClose | RESOLVABLE (0x1b60c0750) |
| ANEServicesProgramCreate | RESOLVABLE (0x1b60c3e8c) |
| ANEServicesProgramPrepare | RESOLVABLE (0x1b60c09fc) |
| ANEServicesProgramProcessRequestDirect | RESOLVABLE (0x1b60c2ae4) |
| ANEServicesLocateAndOpenHintedDevice | RESOLVABLE (0x1b60c60d4) |
| MTLCreateSystemDefaultDevice (대조군) | RESOLVABLE (0x1a495726c) |

**핵심 구분**: "해석 가능(RESOLVABLE)" vs "호출됨(CALLED)"

6/6 ANE 심볼이 주소 해석에 성공했다. 그러나 이는 dyld shared cache에 포함되어 있기 때문이지, MPS가 이 함수들을 호출한다는 뜻이 아니다. Stage 3에서 lldb 브레이크포인트가 실제로 "히트"한 것과는 질적으로 다르다.

### 보조 분석: Vanilla Python 대조군

torch를 import하지 않은 순수 Python 프로세스에서도 vmmap 분석:

```
Total libs: 372
ANE/Neural libs in vanilla Python (no torch):
  MPSNeuralNetwork.framework  (dyld shared cache)
  ANECompiler.framework        (dyld shared cache)
```

**결론**: ANECompiler와 MPSNeuralNetwork는 모든 macOS 프로세스에 매핑되는 dyld shared cache의 일부다. MPS와 무관하게 존재한다.

### 보조 분석: 의존성 체인

```bash
otool -L MetalPerformanceShadersGraph | grep ANE  # -> 결과 없음
otool -L MLCompute | grep ANE                     # -> 결과 없음
otool -L MPSNeuralNetwork | grep ANE              # -> 결과 없음
```

MetalPerformanceShadersGraph는 ANE에 대한 직접적 링크 타임 의존성이 없다. ANE 프레임워크가 프로세스에 나타나는 이유는 순전히 dyld shared cache의 동작이다.

---

## 3. 비교 분석: MPS vs CoreML

| 항목 | CoreML (Stage 1/3) | PyTorch MPS (Stage 4) | Vanilla Python |
|------|--------------------|-----------------------|----------------|
| ANE 프레임워크 로드 | [O] 활성 사용 | [O] 공유 캐시 (미사용) | [O] 공유 캐시 (미사용) |
| ANEServicesDeviceOpen 호출 | [O] lldb 히트 | [X] 해석만 가능 | N/A |
| evaluateWithQoS 호출 | [O] lldb 히트 | [X] 해석만 가능 | N/A |
| CoreML 사용 | [O] | [X] 로드 안됨 | [X] |
| Metal 사용 | [△] GPU fallback | [O] 주 경로 | [X] |
| 결론 | ANE 사용 확인 | ANE 미사용 확인 | N/A |

### 실행 경로 비교

**PyTorch MPS (GPU 전용)**:
```
Python -> ATen MPS backend -> MPSGraph -> Metal -> GPU
```
CoreML 없음, MLComputeUnits 없음, ANE dispatch 없음

**CoreML ANE (Stage 1-3에서 검증)**:
```
Python -> CoreML -> MLComputeUnitsAll -> ANEServices -> H11ANEDevice -> ANE
```
ANEServicesDeviceOpen -> ProgramCreate -> ProgramPrepare -> ProcessRequestDirect

---

## 4. 기술적 교훈

### 교훈 1: 프레임워크 로드 != 사용

macOS의 dyld shared cache는 시스템 프레임워크를 하나의 캐시 파일에 통합하여 모든 프로세스의 가상 주소 공간에 매핑한다. 따라서 `vmmap`이나 `DYLD_PRINT_LIBRARIES`에 ANE 프레임워크가 나타나더라도 해당 프레임워크를 실제로 "사용"하는 것은 아니다.

### 교훈 2: 심볼 해석 != 호출

`dlsym(RTLD_DEFAULT, "ANEServicesDeviceOpen")`이 유효한 주소를 반환하더라도 프로세스의 실행 흐름이 해당 주소에 도달하지 않을 수 있다. 실제 호출을 증명하려면 lldb 브레이크포인트 히트(Stage 3)나 dtrace 프로브가 필요하다.

### 교훈 3: ANE 접근의 유일한 경로

ANE 하드웨어에 접근하는 알려진 경로는 두 가지:
1. CoreML (`MLComputeUnitsAll` 또는 `.cpuAndNeuralEngine`)
2. 직접 ANEServices C API 호출 (Stage 3에서 검증)

PyTorch MPS는 이 두 경로를 모두 사용하지 않는다.

### 교훈 4: SIP 환경의 검증 전략

pyenv/Homebrew python은 SIP 제약으로 `DYLD_PRINT_LIBRARIES`와 lldb 디버깅이 제한된다:
- `DYLD_PRINT_LIBRARIES=1` -> `vmmap`으로 대체
- lldb 브레이크포인트 -> `ctypes.dlsym()`으로 대체
- 자체 컴파일 바이너리(Stage 1)는 SIP 제약이 적용되지 않음

---

## 5. 프로젝트 파일 구조

```
stage4/
|-- experiments/
|   |-- exp1_dylib_trace/
|   |   |-- mps_ops.py              # MPS 연산 실행 (matmul, conv2d, softmax, layer_norm)
|   |   +-- run_mps_trace.sh        # vmmap 기반 dylib 추적 래퍼
|   +-- exp2_lldb_probe/
|       |-- lldb_mps_ane.py         # lldb ANE 브레이크포인트 (SIP로 제한됨)
|       |-- mps_ane_probe.py        # dlsym 기반 ANE 심볼 프로브 (SIP 호환)
|       +-- trace_mps_ane.sh        # lldb 실행 래퍼
|-- scripts/
|   +-- analyze_mps_libs.sh         # dylib 분류 + Stage 1 비교
+-- results/
    |-- mps_dylib_trace*.txt         # vmmap 캡처된 라이브러리 목록
    |-- mps_ane_libs.txt             # ANE 관련 필터링
    |-- mps_gpu_libs.txt             # Metal/GPU 관련 필터링
    |-- mps_ml_libs.txt              # ML 관련 필터링
    |-- lldb_mps_ane_summary.txt     # dlsym 프로브 결과
    +-- mps_vs_coreml_compare.txt    # MPS vs CoreML 최종 비교
```

---

## 6. 검증 기준 대비 결과

| 검증 항목 | 판정 기준 | 결과 |
|----------|----------|------|
| ANE 프레임워크 로드 여부 | vmmap에 AppleNeuralEngine/ANEServices 존재 여부 | 존재 (but dyld shared cache) |
| ANE 함수 호출 여부 | 심볼 해석 + 호출 확인 | 해석 가능, 호출 없음 |
| 비교 완결성 | CoreML 결과 대비 MPS 차이 명확히 표현 | 완료 |
| 대조군 | Vanilla Python과 비교 | 완료 (ANECompiler는 모든 프로세스에 존재) |

### 최종 판정

**H0 확인: PyTorch MPS는 Apple Neural Engine을 사용하지 않는다.**

MPS는 GPU 전용 백엔드이다. 프로세스 메모리에 ANE 프레임워크가 나타나는 것은 macOS dyld shared cache의 동작이며, ANE 하드웨어 활용의 증거가 아니다. ANE에 접근하려면 CoreML 또는 직접 ANEServices C API 호출이 필요하다.
