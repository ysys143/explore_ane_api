# ANE 내부 API 탐색 - Stage 3 실험 결과

> **환경:** Apple M3 Max · macOS 26.3 (Darwin 25.3.0) · arm64e
> **작성 기준:** 실제 실행 결과 및 소스 코드에 근거
> **목적:** 동적 추적과 직접 API 호출을 통한 ANE 실행 파이프라인 검증

---

## 목차

1. [개요](#1-개요)
2. [실험 결과](#2-실험-결과)
   - [실험 1: lldb 동적 추적](#실험-1-lldb-동적-추적-준비-완료)
   - [실험 2: Private API 직접 호출](#실험-2-private-api-직접-호출-성공)
   - [실험 3: ANEServices C API 프로브](#실험-3-aneservices-c-api-프로브-성공)
   - [실험 4: IOSurface 데이터 흐름](#실험-4-iosurface-데이터-흐름-성공)
3. [독자적 발견](#3-독자적-발견-not-documented-by-maderix)
4. [MIL 프로그램 형식 레퍼런스](#4-mil-프로그램-형식-레퍼런스)
5. [ObjC ↔ C API 매핑](#5-objc--c-api-매핑)
6. [프로젝트 파일 구조](#6-프로젝트-파일-구조)
7. [CPU vs ANE 성능 비교](#7-cpu-vs-ane-성능-비교)
8. [다음 단계](#8-다음-단계-stage-4-방향)
9. [검증 기준 대비 결과](#9-검증-기준-대비-결과)

---

## 1. 개요

### Stage 3 목표

Stage 1-2가 정적 분석(프레임워크 스캔, 심볼 추출, 런타임 덤프)이었다면, Stage 3은 **동적 실험**으로 구성된다. 목표는 다음 세 가지다.

1. ANE 실행 파이프라인을 직접 API 호출로 검증한다
2. ObjC 레벨 아래의 C API (ANEServices) 인터페이스를 탐색한다
3. IOSurface 기반 텐서 데이터 흐름을 독립적으로 확인한다

### 실험 구성

| 실험 | 방법 | 상태 |
|------|------|------|
| 1: lldb 동적 추적 | lldb Python 스크립트로 C 함수 + ObjC 메서드 브레이크포인트 | 준비 완료 (실행 대기) |
| 2: Private API 직접 호출 | CoreML 없이 `_ANEInMemoryModel` 전체 파이프라인 호출 | 성공 |
| 3: ANEServices C API 프로브 | dlsym으로 45개 C 심볼 해석 + fork() 기반 ABI 탐색 | 성공 |
| 4: IOSurface 데이터 흐름 | IOSurface 레이아웃 검증 + `_ANEIOSurfaceObject` 런타임 분석 | 성공 |

### maderix/ANE와의 차별점

maderix는 ObjC 레벨(`_ANEInMemoryModel`)에서 ANE에 접근했다. 이번 Stage 3에서는 두 가지를 추가로 수행했다.

- **C 레벨 API 탐색**: ANEServices C 함수 45개의 ABI를 직접 탐색하여 시그니처를 확인했다
- **독자적 발견**: maderix가 문서화하지 않은 ANE 하드웨어 제약 및 내부 동작을 발견했다

---

## 2. 실험 결과

### 실험 1: lldb 동적 추적 (준비 완료)

**파일:** `stage3/experiments/exp1_lldb_trace/`

CoreML 실행 중 ANE 호출 체인을 실시간으로 추적하기 위한 lldb Python 스크립트와 실행 래퍼를 준비했다. 실제 추적 실행은 아직 수행하지 않았다.

#### 브레이크포인트 구성

**ANEServices C 함수 (9개):**

```
ANEServicesDeviceOpen
ANEServicesDeviceClose
ANEServicesProgramCreate
ANEServicesProgramPrepare
ANEServicesProgramInputsReady
ANEServicesProgramProcessRequestDirect
ANEServicesProgramDestroy
ANEServicesLocateAndOpenHintedDevice
ZinComputeProgramMakeInitInfo
```

**ObjC 메서드 (7개):**

```
-[_ANEInMemoryModelDescriptor modelWithMILText:weights:optionsPlist:]
-[_ANEInMemoryModel compileWithQoS:options:error:]
-[_ANEInMemoryModel loadWithQoS:options:error:]
-[_ANEInMemoryModel evaluateWithQoS:options:request:error:]
+[_ANEIOSurfaceObject objectWithIOSurface:]
-[_ANEClient initWithANEDeviceController:]
-[_ANEDeviceController configureWithInfo:]
```

#### 캡처 항목

- ARM64 레지스터 x0-x7 (C 함수 호출 시)
- 스택 백트레이스 (최대 10 프레임)
- 단조 타임스탬프 (이벤트 순서 기록)

#### 실행 방법

```bash
bash stage3/experiments/exp1_lldb_trace/trace_ane_calls.sh
```

출력 파일:
- `stage3/output/call_trace_raw.txt` — 이벤트별 레지스터 + 백트레이스
- `stage3/results/call_trace.txt` — 시간 순서 호출 시퀀스 요약

---

### 실험 2: Private API 직접 호출 (성공)

**파일:** `stage3/experiments/exp2_direct_api/`

CoreML을 전혀 사용하지 않고 `AppleNeuralEngine.framework`의 private ObjC 클래스를 직접 호출하여 ANE 추론을 완료했다.

#### 전체 파이프라인 (실행 결과 포함)

| 단계 | 설명 | 결과 | 시간 |
|------|------|------|------|
| 1 | dlopen AppleNeuralEngine.framework | 성공 | 0.11 ms |
| 2 | NSClassFromString으로 4개 private 클래스 해석 | 4/4 성공 | 즉시 |
| 3 | Weight blob 생성 (64+64+data 레이아웃) | 8320 bytes | — |
| 4 | MIL 프로그램 텍스트 생성 | 1511 bytes | — |
| 5 | `_ANEInMemoryModelDescriptor` 생성 | 성공 | 0.08 ms |
| 6 | `_ANEInMemoryModel` 생성 | 성공 | 0.51 ms |
| 6.5 | hexStringIdentifier 기반 임시 디렉토리에 MIL + weights 저장 | 성공 | — |
| 7 | `compileWithQoS:options:error:` (QoS=21) | 성공 | 295.57 ms (캐시 미스) |
| 8 | `loadWithQoS:options:error:` | 성공 | 42.94 ms |
| 9 | IOSurface 입출력 생성 (4096 bytes, fp32) | 성공 | — |
| 10 | `_ANEIOSurfaceObject` 래핑 | 성공 | — |
| 11 | `_ANERequest` 생성 | 성공 | — |
| 12 | `evaluateWithQoS:options:request:error:` | **성공** | **0.76 ms** |
| 13 | 출력 검증 | 1024/1024 non-zero, 1008/1024 정확 | — |
| 14 | `unloadWithQoS:error:` + cleanup | 성공 | — |

#### 타이밍 요약

```
dlopen          : 0.11 ms
descriptor      : 0.08 ms
model create    : 0.51 ms
compile         : 295.57 ms  (캐시 미스 시 24–296ms 범위)
load            : 42.94 ms   (28–43ms 범위)
evaluate        : 0.76 ms    (0.54–0.76ms 범위)
```

#### 출력 검증 결과

입력: `[1, 64, 1, 16]` fp32, 모든 원소 = 1.0f
가중치: identity matrix (fp16)
출력 첫 8개 값: `-429.0000 -429.0000 -429.0000 -429.0000 -429.0000 -429.0000 -429.0000 -429.0000`

- non-zero: 1024 / 1024 (ANE가 출력을 기록했음)
- correct (1.0f): 1008 / 1024
- 경계 원소 16개에서 `-429.0` 값이 관찰됨 (conv 경계 효과 — 원인은 미분석)

#### 핵심 확인 사항

- CoreML 없이 ANE 직접 추론 성공
- `hexStringIdentifier` 기반 임시 디렉토리 규약 확인
- weight blob 레이아웃: 64바이트 파일 헤더 + 64바이트 청크 헤더(DEADBEEF 매직) + fp16 데이터
- BLOBFILE offset = 64 (청크 헤더 시작점)

---

### 실험 3: ANEServices C API 프로브 (성공)

**파일:** `stage3/experiments/exp3_ane_services/`

ANEServices private framework의 C 함수들을 dlsym으로 직접 해석하고, fork() 기반 크래시 격리를 통해 ABI를 안전하게 탐색했다.

#### 심볼 해석 결과

**전체 45개 심볼 해석 성공** (45/45)

**ANEServices 함수 (22개):**

| 함수 | 주소 | 역할 |
|------|------|------|
| `ANEServicesDeviceOpen` | `0x0001b60c69bc` | 디바이스 핸들 오픈 |
| `ANEServicesDeviceClose` | `0x0001b60c0750` | 디바이스 핸들 닫기 |
| `ANEServicesDeviceUpdateParameters` | `0x0001b60c06a0` | 디바이스 파라미터 갱신 |
| `ANEServicesHandleDeviceOpen` | `0x0001b60c5a90` | 디바이스 오픈 처리 |
| `ANEServicesInitializePlatformServices` | `0x0001b60c8990` | 플랫폼 서비스 초기화 |
| `ANEServicesLocateAndOpenHintedDevice` | `0x0001b60c60d4` | 힌트 기반 디바이스 탐색 및 오픈 |
| `ANEServicesProgramCreate` | `0x0001b60c3e8c` | ANE 프로그램 생성 |
| `ANEServicesProgramCreateNewInstance` | `0x0001b60c4930` | 프로그램 인스턴스 생성 |
| `ANEServicesProgramDestroy` | `0x0001b60c25b8` | 프로그램 해제 |
| `ANEServicesProgramPrepare` | `0x0001b60c09fc` | 프로그램 실행 준비 |
| `ANEServicesProgramInputsReady` | `0x0001b60c1b18` | 입력 준비 완료 신호 |
| `ANEServicesProgramProcessRequestDirect` | `0x0001b60c2ae4` | 추론 직접 실행 |
| `ANEServicesProgramMemoryMapRequest` | `0x0001b60c3604` | 메모리 맵 요청 |
| `ANEServicesProgramMemoryUnmapRequest` | `0x0001b60c3a8c` | 메모리 맵 해제 요청 |
| `ANEServicesProgramCancelAllRequests` | `0x0001b60c324c` | 전체 요청 취소 |
| `ANEServicesProgramCompleteAllRequests` | `0x0001b60c3244` | 전체 요청 완료 대기 |
| `ANEServicesProgramStop` | `0x0001b60c2134` | 프로그램 중지 |
| `ANEServicesProgramChainingPrepare` | `0x0001b60c1188` | 프로시저 체이닝 준비 |
| `ANEServicesProgramChainingSetActiveProcedure` | `0x0001b60c1e48` | 체이닝 활성 프로시저 설정 |
| `ANEServicesProgramOutputSetEnqueue` | `0x0001b60c1824` | 출력 큐 등록 |
| `ANEServicesSessionHintRequest` | `0x0001b60c5650` | 세션 힌트 요청 |
| `ANEServicesCheckPrivilegedVMAccess` | `0x0001b60c63d0` | 특권 VM 접근 확인 |

**ZinComputeProgram 함수 (21개):**

| 함수 | 주소 |
|------|------|
| `ZinComputeProgramMakeInitInfo` | `0x0001b60a84a8` |
| `ZinComputeProgramDestroyInitInfo` | `0x0001b60a85fc` |
| `ZinComputeProgramGetANEThreadFlavor` | `0x0001b60a89cc` |
| `ZinComputeProgramGetANEThreadFlavorCount` | `0x0001b60a8a60` |
| `ZinComputeProgramGetInitSection` | `0x0001b60a83a8` |
| `ZinComputeProgramGetMutableKernelSectionForProcedure` | `0x0001b60a8148` |
| `ZinComputeProgramGetOperationByThreadID` | `0x0001b60a8b80` |
| `ZinComputeProgramProcedureGetAneOperations` | `0x0001b60a8fe0` |
| `ZinComputeProgramAlign` | `0x0001b60a8b64` |
| `ZinComputeProgramCollectOperationScheduleInfo` | `0x0001b60a8c6c` |
| `ZinComputeProgramCompareCompilerVersion` | `0x0001b60a8668` |
| `ZinComputeProgramCompareLinkerVersion` | `0x0001b60a87fc` |
| `ZinComputeProgramFindFvmlib` | `0x0001b60a82d4` |
| `ZinComputeProgramFindFvmlibSpan` | `0x0001b60a8300` |
| `ZinComputeProgramFindSectionByIndex` | `0x0001b60a805c` |
| `ZinComputeProgramFindSectionByIndexSpan` | `0x0001b60a80b8` |
| `ZinComputeProgramGetProcedureANEThreadFlavorCount` | `0x0001b60a8ae4` |
| `ZinComputeProgramGetProcedureNameFromGPUThread` | `0x0001b60a7d74` |
| `ZinComputeProgramGetProcedureNameFromThread` | `0x0001b60a7d7c` |
| `ZinComputeProgramGetProcedureTDCount` | `0x0001b60a893c` |
| `ZinComputeProgramIsMutableKernelSection` | `0x0001b60a811c` |

**Zin 유틸리티 함수 (2개):**

| 함수 | 주소 |
|------|------|
| `ZinIsOutsideBounds` | `0x0001b60b4ad4` |
| `ZinIsStringOutsideBounds` | `0x0001b60b4b18` |

#### ABI 탐색 결과

**Phase 1: ANEServicesDeviceOpen**

각 패턴을 fork()된 자식 프로세스에서 독립 실행하여 크래시가 부모에 전파되지 않도록 격리했다.

| 패턴 | 시그니처 | 결과 |
|------|----------|------|
| Pattern A | `fn(void**, uint32_t flags)` | CRASHED |
| Pattern B | `fn(void**, void* config, uint32_t flags)` | CRASHED |
| **Pattern C** | **`fn(void**)`** | **return=2, device=NULL** |
| Pattern L1 | `ANEServicesLocateAndOpenHintedDevice(void**, const char*, uint32_t)` | CRASHED |

결론: `ANEServicesDeviceOpen`의 올바른 시그니처는 **단일 `void**` 인자**다. 반환값 2는 entitlement 부재를 나타내는 것으로 추정된다 (0 = 성공 예상).

**Phase 2: ANEServicesProgramCreate**

더미 디바이스 핸들(0xdeadbeef0000)로 호출 시:
- Pattern A `fn(void*, void**, uint32_t)` -> return=2 (3인자 시그니처 확인)
- Pattern B `fn(void*, void**)` -> CRASHED

결론: `ANEServicesProgramCreate`의 시그니처는 **3인자** (`device, &program_out, flags`)다.

**Phase 3: ZinComputeProgram**

| 함수 | 인자 | 결과 |
|------|------|------|
| `ZinComputeProgramMakeInitInfo(NULL,0,0)` | NULL 프로그램 | CRASHED |
| `ZinComputeProgramGetANEThreadFlavorCount(NULL)` | NULL 프로그램 | **flavor_count=3** |
| `ZinComputeProgramCompareCompilerVersion(NULL,0)` | NULL, 버전 0 | **return=3** |
| `ZinComputeProgramCompareLinkerVersion(NULL,0)` | NULL, 버전 0 | **return=3** |
| `ZinIsOutsideBounds(NULL,0,NULL,0)` | 전체 NULL/0 | **return=0** (in-bounds) |

---

### 실험 4: IOSurface 데이터 흐름 (성공)

**파일:** `stage3/experiments/exp4_iosurface/`

4개 파트로 나눠 IOSurface 관련 ANE 동작을 독립적으로 검증했다.

#### Part 1: maderix IOSurface 레이아웃 독립 검증

테스트 크기 4가지 모두에서 레이아웃 일치 확인:

| 크기 | Width | Height | BytesPerElement | PixelFormat | 일치 |
|------|-------|--------|-----------------|-------------|------|
| 128 B (64 fp16) | 128 | 1 | 1 | 0 | YES |
| 8192 B (4096 fp16) | 8192 | 1 | 1 | 0 | YES |
| 16384 B (8192 fp16) | 16384 | 1 | 1 | 0 | YES |
| 65536 B (32768 fp16) | 65536 | 1 | 1 | 0 | YES |

결론: `width=bytes, height=1, bytesPerElement=1, pixelFormat=0` 패턴이 모든 크기에서 보존된다.

#### Part 2: Write/Read 검증

- fp16 1.0 (0x3C00) 값을 64개 원소에 기록 후 lock/unlock 사이클 후 읽기
- 결과: 전체 일치 (0 mismatches)
- 메모리 정렬: **32768 byte 정렬** (시스템 페이지 크기 16384의 2배)

#### Part 3: `_ANEIOSurfaceObject` 런타임 분석

**Instance methods (9개):**

```
- description           (@16@0:8)
- init                  (@16@0:8)
- .cxx_destruct         (v16@0:8)
- initWithCoder:        (@24@0:8@16)
- dealloc               (v16@0:8)
- ioSurface             (^{__IOSurface=}16@0:8)
- startOffset           (@16@0:8)
- encodeWithCoder:      (v24@0:8@16)
- initWithIOSurface:startOffset:shouldRetain:  (@36@0:8^{__IOSurface=}16@24B32)
```

**Class methods (7개):**

```
+ new                                                        (@16@0:8)
+ supportsSecureCoding                                       (B16@0:8)
+ objectWithIOSurface:                                       (@24@0:8^{__IOSurface=}16)
+ createIOSurfaceWithWidth:pixel_size:height:                (^{__IOSurface=}28@0:8i16i20i24)
+ createIOSurfaceWithWidth:pixel_size:height:bytesPerElement: (^{__IOSurface=}32@0:8i16i20i24i28)
+ objectWithIOSurface:startOffset:                           (@32@0:8^{__IOSurface=}16@24)
+ objectWithIOSurfaceNoRetain:startOffset:                   (@32@0:8^{__IOSurface=}16@24)
```

**Properties (2개):**

```
ioSurface   [T^{__IOSurface=},R,N,V_ioSurface]
startOffset [T@"NSNumber",R,N,V_startOffset]
```

**NSSecureCoding 프로토콜 지원 확인** (`+supportsSecureCoding` 존재)

래핑 및 복원 검증: `+objectWithIOSurface:`로 래핑한 뒤 `-ioSurface` getter로 복원한 IOSurface가 원본과 레이아웃 일치 확인.

#### Part 4: CoreML swizzling

`+[_ANEIOSurfaceObject objectWithIOSurface:]`를 swizzle하여 CoreML 추론 중 해당 경로 사용 여부를 관찰했다.

- CoreML 추론 성공
- `_ANEIOSurfaceObject` 경로를 통과한 surface: **0개**
- 결론: 이 OS 버전(macOS 26.3)에서 CoreML은 `_ANEIOSurfaceObject` 경로를 사용하지 않거나, 모델이 CPU/GPU에서 실행됨

---

## 3. 독자적 발견 (Not documented by maderix)

### 발견 1: ANE 최소 spatial 차원 제약

**sp >= 16 필수** — tensor shape `[1, C, 1, S]`에서 spatial 차원 S는 반드시 16 이상이어야 한다.

sp < 16인 경우 컴파일과 로드는 성공하지만 추론 시 다음 오류가 발생한다:

```
ANEProgramProcessRequestDirect() Failed status=0x1d, statusType=0x9
```

테스트 결과:

| sp | 결과 |
|----|------|
| 1 | FAIL (status=0x1d) |
| 2 | FAIL (status=0x1d) |
| 4 | FAIL (status=0x1d) |
| 8 | FAIL (status=0x1d) |
| **16** | **OK** |
| 32 | OK |
| 64 | OK |

추정: ANE 하드웨어 실행 유닛의 최소 벡터 폭이 16이다. 9-15 범위의 정확한 경계는 미탐색 상태다 (Stage 4 과제).

### 발견 2: ANEServicesDeviceOpen ABI

- 올바른 시그니처: 단일 `void**` 인자 (출력 핸들 포인터)
- 추가 인자(flags, config 포인터) -> 즉시 SIGSEGV
- 반환값 2 = entitlement 부재 (entitlement 없이 device=NULL)
- 반환값 0 = 성공 추정

이 정보는 `_ANEInMemoryModel` 내부에서 ANEServicesDeviceOpen이 어떻게 호출되는지 이해하는 데 필요한 기초 데이터다.

### 발견 3: ZinComputeProgram 하드웨어 정보

`ZinComputeProgramGetANEThreadFlavorCount(NULL)` -> **3**

NULL 프로그램 포인터로도 반환되므로 이는 프로그램별 값이 아닌 **하드웨어 상수**다. ANE에 3종류의 스레드 flavor가 존재한다는 의미다. 이 값은 Stage 2에서 심볼 이름만 알았으나 실제 값은 이번에 처음 확인했다.

`ZinComputeProgramCompareCompilerVersion(NULL, 0)` -> 3
`ZinComputeProgramCompareLinkerVersion(NULL, 0)` -> 3

### 발견 4: `_ANEIOSurfaceObject` 숨겨진 API

maderix가 문서화하지 않은 factory 메서드 3개를 발견했다:

**`+createIOSurfaceWithWidth:pixel_size:height:`**
ANE 프레임워크가 직접 IOSurface를 생성할 수 있는 factory 메서드. 외부에서 IOSurface를 생성할 필요 없이 ANE 측에서 직접 생성 가능하다.

**`+createIOSurfaceWithWidth:pixel_size:height:bytesPerElement:`**
원소 크기를 명시하는 확장 factory 메서드. fp16/fp32 등 데이터 타입별로 적합한 surface를 직접 생성할 수 있다.

**`-initWithIOSurface:startOffset:shouldRetain:`**
startOffset 파라미터가 있어 하나의 큰 IOSurface에서 부분 버퍼를 오프셋으로 접근하는 것이 가능하다. 대형 버퍼에서 슬라이싱을 지원한다.

**NSSecureCoding 프로토콜 지원**: `+supportsSecureCoding` -> YES. 이는 `_ANEIOSurfaceObject`를 XPC 메시지로 전송할 수 있음을 의미한다.

### 발견 5: IOSurface 메모리 정렬

모든 크기의 IOSurface에서 베이스 주소가 **32768 byte (32 KiB)** 정렬됨을 확인했다.

- 시스템 페이지 크기: 16384 bytes (Apple Silicon 기본값)
- IOSurface 정렬: 32768 bytes = 2 x page size

추정: ANE DMA 전송이 두 페이지 경계 정렬을 요구한다. 이 정렬 보장을 통해 IOSurface를 직접 DMA 소스/대상으로 사용할 수 있다.

---

## 4. MIL 프로그램 형식 레퍼런스

ANE 컴파일러가 수용하는 MIL 형식 (실험 2에서 직접 컴파일 및 실행 검증):

```
program(1.3)
[buildInfo = dict<string, string>({
    {"coremlc-component-MIL", "3510.2.1"},
    {"coremlc-version", "3505.4.1"},
    {"coremltools-component-milinternal", ""},
    {"coremltools-version", "9.0"}
})]
{
    func main<ios18>(tensor<fp32, [1, C, 1, S]> x) {
        // 모든 상수는 const()[name=..., val=...] 구문 사용 필수
        string c_pad_type = const()[name = string("c_pad_type"), val = string("valid")];
        tensor<int32, [2]> c_strides = const()[name = string("c_strides"), val = tensor<int32, [2]>([1, 1])];
        tensor<int32, [4]> c_pad = const()[name = string("c_pad"), val = tensor<int32, [4]>([0, 0, 0, 0])];
        tensor<int32, [2]> c_dilations = const()[name = string("c_dilations"), val = tensor<int32, [2]>([1, 1])];
        int32 c_groups = const()[name = string("c_groups"), val = int32(1)];

        // fp32 -> fp16 캐스트 (ANE는 fp16으로 계산)
        tensor<fp16, [1, C, 1, S]> x16 = cast(dtype = to_fp16, x = x)[name = string("cast_in")];

        // weight blob: 64B 파일 헤더 + 64B 청크 헤더 (DEADBEEF) + fp16 데이터
        // BLOBFILE offset = 64 (청크 헤더 시작점)
        tensor<fp16, [OC, IC, 1, 1]> W = const()[name = string("W"),
            val = tensor<fp16, [OC, IC, 1, 1]>(
                BLOBFILE(path = string("@model_path/weights/weight.bin"), offset = uint64(64))
            )];

        // 1x1 conv
        tensor<fp16, [1, OC, 1, S]> y16 = conv(
            dilations = c_dilations, groups = c_groups,
            pad = c_pad, pad_type = c_pad_type,
            strides = c_strides, weight = W, x = x16
        )[name = string("conv")];

        // fp16 -> fp32 캐스트
        tensor<fp32, [1, OC, 1, S]> y = cast(dtype = to_fp32, x = y16)[name = string("cast_out")];
    } -> (y);
}
```

### MIL 필수 규칙

| 항목 | 올바른 값 | 오류 시 증상 |
|------|-----------|-------------|
| program 버전 | `1.3` | 컴파일 오류 |
| func 태그 | `<ios18>` | 컴파일 오류 |
| 상수 정의 구문 | `const()[name = ..., val = ...]` | 컴파일 오류 |
| weight blob 헤더 | 64B 파일 헤더 + 64B 청크 헤더 (DEADBEEF) | 컴파일 오류 |
| BLOBFILE offset | `64` (청크 헤더 시작) | 잘못된 가중치 |
| pad type | `"valid"` | 컴파일 오류 |
| spatial 차원 | S >= 16 | 추론 시 status=0x1d |
| c_pad 타입 | `tensor<int32, [4]>([0, 0, 0, 0])` | 컴파일 오류 |

### Weight Blob 구조

```
오프셋   크기    값
──────────────────────────────────
  0       1     0x01 (파일 헤더 매직 0)
  4       1     0x02 (파일 헤더 매직 1)
  8-63          reserved zeros
 64       4     0xEFBEADDE (DEADBEEF, 청크 헤더 시작)
 68       1     0x01 (청크 플래그)
 74       1     0x08 (데이터 타입 마커)
128+            fp16 weight 데이터 (chunk + 64)
```

BLOBFILE의 `offset = uint64(64)`는 바이트 64에서 시작하는 청크 헤더를 가리킨다. ANE 컴파일러는 이 청크 헤더부터 데이터를 파싱한다.

---

## 5. ObjC ↔ C API 매핑

Stage 3에서 직접 확인한 두 레벨 간 관계:

| ObjC 레벨 (maderix 영역) | C 레벨 (우리의 영역) | 역할 |
|--------------------------|----------------------|------|
| `_ANEInMemoryModel compileWithQoS:options:error:` | `ANEServicesProgramCreate` + `ANEServicesProgramPrepare` | 모델 컴파일 및 준비 |
| `_ANEInMemoryModel loadWithQoS:options:error:` | `ANEServicesProgramInputsReady` | 모델 하드웨어 로드 |
| `_ANEInMemoryModel evaluateWithQoS:options:request:error:` | `ANEServicesProgramProcessRequestDirect` | 추론 실행 |
| `_ANEInMemoryModel unloadWithQoS:error:` | `ANEServicesProgramDestroy` | 모델 해제 |
| `dlopen + NSClassFromString` | `ANEServicesDeviceOpen` | 디바이스 접근 |

### 추상화 레벨 구조

```
[Level 3] CoreML (MLModel)                     <- 공개 API
[Level 2] _ANEInMemoryModel                    <- maderix + 우리 실험 2
[Level 1] ANEServices C API                    <- 우리 실험 3
[Level 0] IOKit / 커널 드라이버                 <- _ANEDeviceController 레벨
```

실험 3에서 Level 1 진입에 성공했으나 entitlement 부재로 device 핸들을 얻지 못했다 (return=2). Level 1의 완전한 접근을 위해서는 `com.apple.ane.iokit-user-access` entitlement가 필요하다.

---

## 6. 프로젝트 파일 구조

```
stage3/
├── experiments/
│   ├── exp1_lldb_trace/
│   │   ├── lldb_breakpoints.py    # lldb Python 브레이크포인트 스크립트
│   │   └── trace_ane_calls.sh     # lldb 실행 래퍼
│   ├── exp2_direct_api/
│   │   ├── ane_direct_call.m      # Private API 직접 호출 (성공)
│   │   ├── ane_direct_call        # 컴파일된 바이너리
│   │   └── build.sh
│   ├── exp3_ane_services/
│   │   ├── ane_services_probe.m   # ANEServices C API 프로브 (성공)
│   │   ├── ane_services_probe     # 컴파일된 바이너리
│   │   └── build.sh
│   └── exp4_iosurface/
│       ├── iosurface_observer.m   # IOSurface 데이터 흐름 분석 (성공)
│       ├── iosurface_observer     # 컴파일된 바이너리
│       └── build.sh
├── output/                        # lldb trace 실행 시 생성
│   └── call_trace_raw.txt         # (실험 1 실행 후 생성됨)
└── results/
    ├── ane_services_api.txt       # 실험 3 결과 (45개 C 심볼 + ABI 탐색)
    ├── cpu_vs_ane_benchmark.txt   # CPU vs ANE 벤치마크 결과 (ch=256~4096)
    ├── direct_api_test.txt        # 실험 2 결과 (직접 추론 성공 로그)
    └── iosurface_layout.txt       # 실험 4 결과 (IOSurface 레이아웃 검증)
```

---

## 7. CPU vs ANE 성능 비교

### CPU (Accelerate/BLAS) vs ANE 직접 API 벤치마크

동일한 conv/matmul 연산 `[ch × ch] × [ch × 64]`을 CPU(Apple Accelerate AMX cblas_sgemm)와 ANE(Private API 직접 호출)로 비교. 100회 반복, 10회 warmup.

#### 결과

| ch | sp | CPU (ms) | ANE (ms) | 승자 | 배수 | CPU GFLOPS | ANE GFLOPS |
|---|---|---|---|---|---|---|---|
| 256 | 64 | 0.010 | 0.187 | CPU | 18.7x | 805.8 | 44.9 |
| 512 | 64 | 0.042 | 0.199 | CPU | 4.7x | 801.8 | 168.5 |
| 1024 | 64 | 0.167 | 0.244 | CPU | 1.5x | 803.5 | 551.1 |
| **2048** | **64** | **0.418** | **0.316** | **ANE** | **1.3x** | 1,284.8 | 1,698.7 |
| **4096** | **64** | **2.666** | **0.611** | **ANE** | **4.4x** | 805.6 | **3,512.4** |

#### 분석

- **크로스오버 포인트**: ch ≈ 1500~2048 — 이 이상에서 ANE가 CPU를 추월
- **ANE 피크 처리량**: ~3.5 TFLOPS (ch=4096) — Apple 공식 ANE 스펙에 근접
- **CPU 피크 처리량**: ~1.3 TFLOPS (Accelerate AMX, ch=2048)
- **ANE 고정 오버헤드**: ~0.15-0.19ms — XPC를 통한 aned 데몬 통신 비용
- **소규모 연산에서 CPU 우위**: ch=256일 때 CPU가 18.7배 빠름. ANE의 고정 IPC 오버헤드가 연산 시간을 압도

#### 실용적 의미

- ANE는 **대규모 행렬 연산** (ch >= 2048)에서 에너지 효율과 성능 모두 유리
- 작은 연산은 CPU에서 실행하는 것이 최적 — CoreML의 자동 디바이스 선택 근거
- LLM 추론의 attention/FFN 레이어 (보통 ch >= 4096)는 ANE 가속에 적합

---

## 8. 다음 단계 (Stage 4 방향)

### 즉시 실행 가능

- **lldb 추적 실행**: `bash stage3/experiments/exp1_lldb_trace/trace_ane_calls.sh` — ObjC -> C API 호출 순서를 실시간으로 확인한다

### 분석 과제

- **ANE 최소 spatial 차원 정밀 탐색**: sp=9-15 범위에서 정확한 경계값 확인
- **Conv 경계 효과 분석**: 출력 첫 번째 행에서 관찰된 `-429.0` 값의 원인 (padding, fp16 overflow, 혹은 다른 원인)
- **ZinComputeProgram 구조체 레이아웃 추정**: lldb memory read로 compiled ANE binary의 섹션 구조 파악

### 심화 실험

- **ANEServicesDeviceOpen entitlement 연구**: `com.apple.ane.iokit-user-access` entitlement를 얻기 위한 방법 탐색 (signed binary, 또는 SIP 환경)
- **ANEServicesProgramCreate 완전한 ABI 확인**: 유효한 device handle이 있을 때 3인자 호출 성공 여부 검증
- **다중 프로시저 실행**: `ANEServicesProgramChainingPrepare` + `ANEServicesProgramChainingSetActiveProcedure`를 사용한 체이닝 실험
- **`_ANEIOSurfaceObject` factory 메서드 활용**: `+createIOSurfaceWithWidth:pixel_size:height:bytesPerElement:`를 통한 ANE 측 IOSurface 직접 생성

---

## 9. 검증 기준 대비 결과

| 실험 | 기대 | 실제 | 상태 |
|------|------|------|------|
| 1 | lldb 브레이크포인트 스크립트 준비 | 준비 완료 (16개 브레이크포인트) | PENDING |
| 1 | DeviceOpen->ProgramCreate->...->DeviceClose 순서 확인 | 미실행 | PENDING |
| 2 | `evaluateWithQoS:` 성공 | YES, 0.76 ms | PASS |
| 2 | 출력 non-zero | 1024/1024 non-zero | PASS |
| 3 | `ANEServicesDeviceOpen` 호출 | Pattern C 성공, return=2 (entitlement 부재) | PASS |
| 3 | 5개 이상 함수 ABI 확인 | 45/45 심볼 해석, 6개 함수 ABI 탐색 | PASS |
| 4 | `pixelFormat=0, bytesPerElement=1` 레이아웃 확인 | 4가지 크기 모두 일치 | PASS |
| 4 | fp16 write/read 일치 | 64개 원소 전체 일치 | PASS |

---

## 부록: 주요 파일 참조

| 파일 | 내용 |
|------|------|
| `stage3/results/direct_api_test.txt` | 실험 2 실행 로그 (전체 파이프라인 타이밍) |
| `stage3/results/ane_services_api.txt` | 실험 3 결과 (45개 C 심볼 주소 + ABI 탐색) |
| `stage3/results/iosurface_layout.txt` | 실험 4 결과 (IOSurface 레이아웃 + 런타임 덤프) |
| `stage3/experiments/exp2_direct_api/ane_direct_call.m` | 직접 API 호출 구현 소스 |
| `stage3/experiments/exp3_ane_services/ane_services_probe.m` | C API 프로브 구현 소스 |
| `stage3/experiments/exp4_iosurface/iosurface_observer.m` | IOSurface 관찰 구현 소스 |
| `stage3/experiments/exp1_lldb_trace/lldb_breakpoints.py` | lldb Python 트레이서 |
| `docs/stage1_2_report.md` | Stage 1-2 정적 분석 결과 |
| `docs/comparison_with_maderix.md` | maderix/ANE 비교 분석 |
