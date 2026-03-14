# Apple Silicon ML 스택의 실체 - Stage 1-4 종합 교훈

> **환경:** Apple M3 Max · macOS 26.3 (Darwin 25.3.0) · arm64e
> **작성 기준:** Stage 1-4 실험 결과 (추측이 아닌 실증 검증)
> **목적:** ANE 탐색 과정에서 발견한 Apple Silicon ML 스택의 구조적 교훈 정리

---

## 목차

1. [Metal과 CoreML은 경쟁 관계가 아니라 별개의 제품이다](#1-metal과-coreml은-경쟁-관계가-아니라-별개의-제품이다)
2. [ANE 접근의 유일한 경로는 CoreML이다 (또는 private API)](#2-ane-접근의-유일한-경로는-coreml이다-또는-private-api)
3. ["프레임워크 로드"와 "프레임워크 사용"은 다르다](#3-프레임워크-로드와-프레임워크-사용은-다르다)
4. [macOS ML 생태계의 대부분은 ANE를 사용하지 못한다](#4-macos-ml-생태계의-대부분은-ane를-사용하지-못한다)
5. [coremltools가 ANE의 관문이지만 제약이 크다](#5-coremltools가-ane의-관문이지만-제약이-크다)
6. [MLX도 GPU 전용이다](#6-mlx도-gpu-전용이다)
7. [SIP 환경에서의 검증 전략](#7-sip-환경에서의-검증-전략)
8. [이 프로젝트의 의의](#8-이-프로젝트의-의의)
9. [전체 아키텍처 도표](#9-전체-아키텍처-도표)
10. [남은 질문 (향후 탐색 가능)](#10-남은-질문-향후-탐색-가능)

---

## 1. Metal과 CoreML은 경쟁 관계가 아니라 별개의 제품이다

흔한 오해: "Metal과 CoreML은 같은 레벨의 API다", 또는 "Metal을 쓰면 CoreML보다 더 저수준에 접근할 수 있다."

실제는 다르다. 이 둘은 계층 구조상 다른 위치에 있고, 목적도 다르다.

- **Metal**: GPU 컴퓨팅 API. 게임, 그래픽, 범용 GPU 연산. ANE로 가는 경로 없음.
- **CoreML**: ML 추론 프레임워크. MLComputeUnits 설정에 따라 CPU, GPU, ANE 중 선택.
- CoreML은 GPU fallback 경로에서 내부적으로 Metal을 사용한다.
- Metal은 CoreML의 하위 구성 요소로 동작하는 구간이 있다.

| | Metal | CoreML |
|---|---|---|
| 역할 | GPU 컴퓨팅 API | ML 추론 프레임워크 |
| 하드웨어 대상 | GPU만 | CPU + GPU + ANE 중 선택 |
| ANE 접근 | 불가 | MLComputeUnitsAll 시 가능 |
| 관계 | CoreML의 GPU fallback에 사용됨 | Metal을 내부적으로 사용 |

"Metal을 쓰면 ANE에 더 가까이 갈 수 있다"는 관념은 틀렸다. Metal은 ANE와 무관한 별도 하드웨어 경로다.

---

## 2. ANE 접근의 유일한 경로는 CoreML이다 (또는 private API)

Stage 1-4 실험으로 실증된 결과:

| 경로 | ANE 사용 | 근거 |
|------|----------|------|
| CoreML + MLComputeUnitsAll | [O] | Stage 1/3에서 lldb 브레이크포인트 히트 확인 |
| ANEServices C API 직접 호출 | [O] (entitlement 필요) | Stage 3 실험 2에서 검증 |
| PyTorch MPS | [X] | Stage 4 실증 - GPU 전용 경로 |
| MLX | [X] | Metal 직접 사용, CoreML 미경유 |
| Metal 직접 | [X] | ANE로 가는 경로 자체 없음 |

공개 API로 ANE에 접근할 수 있는 유일한 방법은 CoreML이다. 나머지 ML 프레임워크는 모두 Metal -> GPU 경로를 사용한다.

---

## 3. "프레임워크 로드"와 "프레임워크 사용"은 다르다

Stage 4의 가장 중요한 교훈이다.

vmmap으로 MPS Python 프로세스를 확인하면 ANE 관련 프레임워크가 목록에 나타난다.

```
ANECompiler.framework   (vmmap 결과에 존재)
ANEServices.framework   (vmmap 결과에 존재)
AppleNeuralEngine.framework  (vmmap 결과에 존재)
```

이것만 보면 "PyTorch MPS가 ANE를 사용하는가?" 라는 의문이 생긴다. 실제 원인은 다르다.

macOS의 dyld shared cache가 시스템 프레임워크를 단일 캐시 파일에 통합하여 모든 프로세스의 가상 주소 공간에 매핑한다. torch를 import조차 하지 않은 순수 Python에서도 ANECompiler가 vmmap에 나타난다.

검증 계층:

| 계층 | 방법 | 의미 | 증거 강도 |
|------|------|------|---------|
| 1 | vmmap / DYLD_PRINT_LIBRARIES | 프레임워크가 주소 공간에 존재하는가 | 가장 약함 |
| 2 | dlsym 심볼 해석 | 함수 주소를 해석할 수 있는가 | 중간 |
| 3 | lldb 브레이크포인트 히트 | 실행 흐름이 실제로 해당 주소에 도달하는가 | 가장 강함 |

Stage 3에서 CoreML이 ANEServicesDeviceOpen을 실제로 호출함을 lldb 브레이크포인트 히트로 확인했다. Stage 4에서 MPS는 dlsym으로 주소 해석이 되지만 브레이크포인트가 히트되지 않음을 확인했다.

- "로드됨" != "사용됨"
- "해석 가능" != "호출됨"

---

## 4. macOS ML 생태계의 대부분은 ANE를 사용하지 못한다

M3 Max의 ANE는 ~18 TOPS 처리 능력이 있다. 그러나 Apple 자체 기능 외에는 대부분의 시간 동안 유휴 상태다.

**ANE를 사용하는 소프트웨어**: Apple 자체 앱 및 시스템 기능

- Siri 음성 인식
- 받아쓰기 (실시간 키보드)
- Live Text (카메라/이미지 텍스트 인식)
- Photos (얼굴 인식, 장면 분류)
- Spotlight (자연어 검색)

**ANE를 사용하지 못하는 소프트웨어**:

| 소프트웨어 | 백엔드 | 실제 하드웨어 |
|-----------|--------|-------------|
| llama.cpp / Ollama / LM Studio | Metal | GPU |
| Stable Diffusion (AUTOMATIC1111) / ComfyUI | PyTorch MPS | GPU |
| Whisper.cpp | Metal | GPU |
| MLX 기반 도구 전체 | Metal | GPU |

사용자가 M3 Max를 사고 "ML 성능이 좋다"고 느끼는 것은 대부분 GPU 성능이다. ANE의 18 TOPS는 Apple 독점 경로에서만 활용된다.

---

## 5. coremltools가 ANE의 관문이지만 제약이 크다

coremltools: Apple이 만든 Python 패키지. PyTorch, TensorFlow, ONNX, JAX 등에서 학습된 모델을 CoreML 포맷(.mlpackage)으로 변환하는 역할.

변환 경로:

```
PyTorch / TF / ONNX / JAX
    [->] coremltools (변환)
    [->] .mlpackage
    [->] CoreML (런타임)
    [->] ANE
```

**잘 쓰이지 않는 이유**:

| 제약 | 설명 |
|------|------|
| op 호환성 | PyTorch의 모든 연산이 CoreML에 대응되지 않음. 변환 실패 또는 CPU fallback 발생 |
| 정적 shape | CoreML은 입력 shape가 고정되어야 함. LLM의 가변 시퀀스 길이와 충돌 |
| 추론 전용 | 학습(backprop) 불가. 변환 후 fine-tuning 불가 |
| Apple 전용 | macOS/iOS만 지원. 크로스 플랫폼 포기 |
| 디버깅 어려움 | 변환 후 어떤 op이 ANE에서 실행되고 어떤 op이 GPU로 fallback됐는지 추적 곤란 |

LLM 서빙 도구(llama.cpp, Ollama 등)가 CoreML 변환 경로를 사용하지 않는 주된 이유는 위의 제약 때문이다.

---

## 6. MLX도 GPU 전용이다

흔한 오해: "MLX는 Apple이 직접 만든 ML 프레임워크이므로 ANE를 사용할 것이다."

실제 실행 경로:

| 프레임워크 | 경로 | 종착점 |
|-----------|------|--------|
| MLX | Python -> MLX -> Metal -> GPU | GPU |
| PyTorch MPS | Python -> ATen -> MPSGraph -> Metal -> GPU | GPU |
| CoreML | Python -> CoreML -> MLComputeUnitsAll -> ANEServices -> ANE | ANE |

MLX는 Apple이 만들었지만 CoreML을 거치지 않는다. Metal을 직접 사용하여 GPU에서 연산한다. ANE 접근 경로가 없다.

Apple이 MLX에서 ANE를 지원하지 않는 이유는 공식적으로 밝혀지지 않았다. 다만 ANE의 특성(정적 그래프, 제한된 op 집합, 컴파일 필요)이 MLX의 동적 실행 모델과 맞지 않는 것이 기술적 원인으로 추정된다.

---

## 7. SIP 환경에서의 검증 전략

pyenv 또는 Homebrew로 설치한 Python은 SIP(System Integrity Protection) 제약을 받는다.

| 원래 접근 | SIP 차단 여부 | 대안 |
|----------|------------|------|
| DYLD_PRINT_LIBRARIES=1 | [X] 차단됨 | vmmap (PID 기반) |
| lldb 브레이크포인트 (pyenv shim 대상) | [X] 파일 접근 차단 | ctypes.dlsym() (프로세스 내부) |
| 자체 컴파일 바이너리 (Stage 1 ane_runner) | [O] 제약 없음 | - |

교훈: 검증 도구가 차단될 때 동일한 정보를 얻을 수 있는 대안을 찾는 것이 중요하다.

- vmmap은 DYLD_PRINT_LIBRARIES보다 오히려 더 풍부한 정보를 제공한다 (주소, 크기, 권한 포함).
- ctypes.dlsym()은 lldb보다 제약이 적고 프로세스 내부에서 직접 심볼을 확인할 수 있다.
- 단, 이 대안들은 "해석 가능" 수준의 증거를 제공하며 "호출됨"을 증명하지 않는다. 실제 호출 증명에는 lldb 브레이크포인트 히트(자체 컴파일 바이너리 대상)가 필요하다.

---

## 8. 이 프로젝트의 의의

Stage 3에서 CoreML 없이 ANEServices C API를 직접 호출하는 경로를 탐색했다. 이것은 이론적으로 llama.cpp 같은 프로젝트가 CoreML 변환 과정 없이 ANE 하드웨어에 직접 접근할 가능성을 검증한 것이다.

결과: ANEServicesDeviceOpen에 `com.apple.ane.iokit-user-access` entitlement가 필요하다. 이 entitlement는 Apple의 허가 없이는 서드파티 앱에 부여되지 않는다. App Store 배포 앱에서는 사용 불가하다.

이것이 ANE가 사실상 Apple 독점으로 남아 있는 근본적 이유다.

- [O] CoreML 경로: entitlement 불필요, 공개 API
- [X] ANEServices 직접 경로: entitlement 필수, 비공개 API, App Store 불가

오픈소스 ML 프로젝트가 ANE를 활용하려면 Apple의 정책 변화(entitlement 개방 또는 공개 ANE API 추가)가 선행되어야 한다.

---

## 9. 전체 아키텍처 도표

Stage 1-4 실험을 종합한 Apple Silicon ML 스택 전체 구조:

```
Level 3 (사용자 API)
  PyTorch MPS / MLX / TF  ──[->] GPU 전용 경로
  CoreML                   ──[->] CPU / GPU / ANE 선택 경로

Level 2 (런타임)
  GPU 경로: ATen MPS / MPSGraph / MetalPerformanceShadersGraph
  ANE 경로: Espresso / MIL / ODIE / ANECompiler

Level 1 (하드웨어 인터페이스)
  GPU: Metal + MPS frameworks (public)
  ANE: AppleNeuralEngine + ANEServices (private, entitlement 필요)

Level 0 (커널 드라이버)
  GPU: IOGPU / IOAccelerator / GPUWrangler
  ANE: IOKit / H11ANEDevice
  공유: IOSurface (zero-copy DMA, 32KiB aligned)

하드웨어
  GPU (Metal cores) <── Unified Memory ──> ANE (Neural Engine, 16x4-way units)
```

**각 레벨의 공개 여부**:

| 레벨 | GPU 경로 | ANE 경로 |
|------|---------|---------|
| 사용자 API | [O] 공개 (MPS, MLX, PyTorch) | [O] CoreML만 공개 |
| 런타임 | [O] MPSGraph 일부 공개 | [X] 전부 private |
| 하드웨어 인터페이스 | [O] Metal 공개 | [X] entitlement 필요 |
| 커널 드라이버 | [X] 비공개 | [X] 비공개 |

---

## 10. 남은 질문 (향후 탐색 가능)

Stage 1-4에서 실증된 내용의 경계선 너머에 있는 질문들:

1. CoreML 변환 시 어떤 op이 ANE에서 실행되고 어떤 op이 GPU로 fallback되는가? Espresso 내부의 dispatch 로직 분석이 필요하다.

2. ANEServices C API로 CoreML 없이 직접 ANE inference가 가능한가? entitlement를 우회하거나 별도로 취득하는 방법이 있는가?

3. Apple이 향후 MLX에 ANE 지원을 추가할 가능성은? 기술적으로는 CoreML 경로를 MLX 백엔드로 연결하는 것이 가능하다.

4. ANE의 실제 throughput과 GPU 대비 어떤 워크로드에서 이점이 있는가? 특히 attention 연산, quantized matmul에서의 비교.

5. ODIE(CoreML 내부 최적화 엔진)가 op를 ANE/GPU/CPU로 분배하는 기준은 무엇인가? shape, dtype, op 종류 중 어떤 요소가 dispatch 결정에 가장 큰 영향을 주는가?
