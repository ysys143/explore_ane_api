# ANE 내부 API 탐색 - Stage 2 결과 보고서

> **환경:** Apple M3 Max · macOS 26.3 (Darwin 25.3.0) · arm64e
> **작성 기준:** 실제 실행 결과 및 추출된 심볼 데이터에 근거
> **목적:** Stage 1에서 발견한 후보 프레임워크의 내부 구조를 분석하여 하드웨어 접근 가능성이 있는 클래스와 함수를 좁히기

---

## 목차

1. [개요](#1-개요)
2. [접근 방법](#2-접근-방법)
3. [도구](#3-도구)
4. [분석 대상 프레임워크](#4-분석-대상-프레임워크)
5. [핵심 결과](#5-핵심-결과)
   - [5.1 ObjC Runtime Dump 결과](#51-objc-runtime-dump-결과)
   - [5.2 ANEServices C 함수](#52-aneservices-c-함수-46개)
   - [5.3 하드웨어 후보 심볼](#53-하드웨어-후보-심볼-21개)
   - [5.4 ANE 실행 파이프라인 추론](#54-ane-실행-파이프라인-추론)
   - [5.5 ANECompiler 심볼 분석](#55-anecompiler-심볼-분석)
   - [5.6 문자열 테이블 분석 하이라이트](#56-문자열-테이블-분석-하이라이트)
6. [파일 구조](#6-파일-구조)
7. [다음 단계로의 연결](#7-다음-단계로의-연결)

---

## 1. 개요

### Stage 2 목표

Stage 1이 ANE가 실제로 동작하는 실행 환경을 구성하고 관련 프레임워크 목록을 확보하는 단계였다면, Stage 2는 **정적 분석**으로 구성된다. 목표는 다음 세 가지다.

1. Stage 1에서 발견한 후보 프레임워크의 내부 클래스·함수 전체 목록을 추출한다
2. 하드웨어 직접 접근 가능성이 있는 심볼을 좁혀 후보 목록을 만든다
3. 실제 API 호출 없이 정적 분석만으로 ANE 실행 파이프라인을 추론한다

### 실행 환경

| 항목 | 값 |
|------|-----|
| 하드웨어 | Apple M3 Max |
| OS | macOS 26.3 (Darwin 25.3.0) |
| 아키텍처 | arm64e (포인터 인증 활성화) |
| 분석 대상 | ANE/NPU 후보 프레임워크 8개 |

---

## 2. 접근 방법

| 단계 | 방법 |
|------|------|
| 1 | dyld shared cache에서 프레임워크 바이너리 심볼 추출 (nm, otool) |
| 2 | ObjC runtime metadata dump (dlopen + objc_copyClassList) |
| 3 | 문자열 테이블 분석 (에러 메시지, 설정 키 등) |
| 4 | 심볼 카테고리 자동 분류 (Python 스크립트) |

---

## 3. 도구

| 파일 | 역할 |
|------|------|
| `stage2/scripts/runtime_dump.m` | ObjC runtime 메타데이터 덤프 (클래스, 메서드, 프로퍼티, 프로토콜) |
| `stage2/scripts/extract_dyld_exports.sh` | dyld shared cache에서 export 심볼 추출 |
| `stage2/scripts/extract_all_symbols.sh` | 전체 심볼 추출 + C/ObjC 분류 |
| `stage2/scripts/categorize_symbols.py` | 심볼 카테고리 자동 분류 (Compiler, Device, Memory, Model, Runtime, Communication, Other) |
| `stage2/scripts/extract_strings.sh` | 문자열 테이블 추출 (ANE, config, error, IOKit 관련) |
| `stage2/scripts/extract_otool_info.sh` | otool로 linked libs, load commands 추출 |
| `stage2/scripts/classdump_xpc.sh` | XPC 서비스 분석 |

---

## 4. 분석 대상 프레임워크

| 프레임워크 | 심볼 수 | 비고 |
|------------|---------|------|
| ANECompiler | 137개 | 컴파일러 레이어 타입 다수 |
| ANECompilerService | 79개 | XPC 서비스 |
| ANEServices | 46개 | C API 집중 (하드웨어 직접 접근) |
| ANEStorageMaintainer | 12개 | |
| AppleNeuralEngine | 42개 | ObjC 클래스 집중 |
| Espresso | 170개 | |
| MilAneflow | 2개 | |
| NeuralNetworks | 22개 | |

---

## 5. 핵심 결과

### 5.1 ObjC Runtime Dump 결과

총 **136개** ANE 관련 클래스 발견.

#### AppleNeuralEngine.framework (34개 클래스)

Stage 3에서 검증된 핵심 4개:

| 클래스 | 역할 |
|--------|------|
| `_ANEInMemoryModelDescriptor` | 모델 기술자 (MIL + weights → descriptor) |
| `_ANEInMemoryModel` | 메모리 내 모델 (compile, load, evaluate) |
| `_ANERequest` | 추론 요청 (inputs, outputs, procedureIndex) |
| `_ANEIOSurfaceObject` | IOSurface 텐서 래퍼 |

기타 중요 클래스:

| 클래스 | 역할 |
|--------|------|
| `_ANEClient` | ANE 클라이언트 (daemon 연결) |
| `_ANEDaemonConnection` | XPC 데몬 연결 |
| `_ANEDeviceController` | 디바이스 제어 |
| `_ANEDeviceInfo` | 디바이스 정보 |
| `_ANEModel` | 일반 모델 클래스 |
| `_ANEBuffer` | 데이터 버퍼 |
| `_ANEWeight` | 가중치 버퍼 |
| `_ANEPerformanceStats` | 성능 통계 |
| `_ANEQoSMapper` | QoS 레벨 매핑 |

전체 runtime dump 결과: `stage2/output/runtime_dump_output.txt` (92KB)

---

### 5.2 ANEServices C 함수 (46개)

Stage 1에서 이름만 발견한 프레임워크의 내부 함수 전체 목록.

#### ANEServices* (22개)

**디바이스 관리:**

```
ANEServicesDeviceOpen
ANEServicesDeviceClose
ANEServicesDeviceUpdateParameters
ANEServicesLocateAndOpenHintedDevice
ANEServicesHandleDeviceOpen
ANEServicesInitializePlatformServices
```

**프로그램 라이프사이클:**

```
ANEServicesProgramCreate
ANEServicesProgramCreateNewInstance
ANEServicesProgramDestroy
ANEServicesProgramPrepare
ANEServicesProgramInputsReady
ANEServicesProgramProcessRequestDirect
ANEServicesProgramStop
```

**메모리/요청:**

```
ANEServicesProgramMemoryMapRequest
ANEServicesProgramMemoryUnmapRequest
ANEServicesProgramCancelAllRequests
ANEServicesProgramCompleteAllRequests
ANEServicesProgramOutputSetEnqueue
```

**체이닝:**

```
ANEServicesProgramChainingPrepare
ANEServicesProgramChainingSetActiveProcedure
```

**기타:**

```
ANEServicesSessionHintRequest
ANEServicesCheckPrivilegedVMAccess
```

#### ZinComputeProgram* (23개)

**초기화:**

```
ZinComputeProgramMakeInitInfo
ZinComputeProgramDestroyInitInfo
ZinComputeProgramGetInitSection
```

**스레드 관리:**

```
ZinComputeProgramGetANEThreadFlavor
ZinComputeProgramGetANEThreadFlavorCount
ZinComputeProgramGetProcedureANEThreadFlavorCount
ZinComputeProgramGetProcedureNameFromThread
ZinComputeProgramGetProcedureNameFromGPUThread
ZinComputeProgramGetProcedureTDCount
```

**프로그램 구조:**

```
ZinComputeProgramGetMutableKernelSectionForProcedure
ZinComputeProgramIsMutableKernelSection
ZinComputeProgramProcedureGetAneOperations
ZinComputeProgramGetOperationByThreadID
ZinComputeProgramCollectOperationScheduleInfo
```

**유틸리티:**

```
ZinComputeProgramAlign
ZinComputeProgramCompareCompilerVersion
ZinComputeProgramCompareLinkerVersion
ZinComputeProgramFindFvmlib
ZinComputeProgramFindFvmlibSpan
ZinComputeProgramFindSectionByIndex
ZinComputeProgramFindSectionByIndexSpan
```

#### Zin* (2개)

```
ZinIsOutsideBounds
ZinIsStringOutsideBounds
```

---

### 5.3 하드웨어 후보 심볼 (21개)

디바이스/하드웨어 직접 접근 관련 심볼 분류:

| 프레임워크 | 심볼 수 | 관련 범주 |
|------------|---------|----------|
| ANECompiler | 5개 | DeviceProperty 관련 |
| ANECompilerService | 3개 | Input/Alignment 관련 |
| ANEServices | 6개 | Device 관련 |
| AppleNeuralEngine | 3개 | DeviceController, DeviceInfo, InputBuffersReady |
| Espresso | 2개 | — |
| 기타 | 2개 | — |

전체 목록: `stage2/results/hardware_candidates.txt`

---

### 5.4 ANE 실행 파이프라인 추론

심볼 이름 분석에서 추론한 ANE 실행 파이프라인. 이 순서는 Stage 3 실험 2·3에서 동적으로 검증되었다.

```
ANEServicesDeviceOpen
  → ANEServicesProgramCreate
    → ANEServicesProgramPrepare
      → ANEServicesProgramInputsReady
        → ANEServicesProgramProcessRequestDirect
          → ANEServicesProgramOutputSetEnqueue
  → ANEServicesProgramDestroy
→ ANEServicesDeviceClose
```

---

### 5.5 ANECompiler 심볼 분석

137개 심볼 중 105개가 Model 카테고리.

**지원 레이어 타입 (컴파일러 기준):**

```
Conv, Concat, Flatten, Gather, Reshape, Transpose,
Pool, Reduce, Softmax, ...
```

**컴파일 모드 (4종):**

| 함수 | 설명 |
|------|------|
| `ANECCompile` | 기본 컴파일 |
| `ANECCompileJIT` | JIT 컴파일 |
| `ANECCompileOffline` | 오프라인 컴파일 |
| `ANECCompileOnline` | 온라인 컴파일 |

**기타:**

- `ANECCreateCompilerOptionDictionary` — 컴파일 옵션 딕셔너리 생성

---

### 5.6 문자열 테이블 분석 하이라이트

ANECompilerService의 에러 문자열에서 발견:

| 문자열 | 의미 |
|--------|------|
| `"ANECCompile() FAILED"` | 컴파일 실패 에러 (Stage 3에서 직접 관찰) |
| 다양한 레이어 검증 에러 메시지 | 레이어별 입력 제약 조건 |

`"ANECCompile() FAILED"` 메시지는 Stage 3 실험 2에서 잘못된 MIL 프로그램을 전달했을 때 실제로 출력됨이 확인되었다.

---

## 6. 파일 구조

```
stage2/
├── scripts/
│   ├── runtime_dump.m              # ObjC runtime 메타데이터 덤프
│   ├── extract_dyld_exports.sh     # dyld export 심볼 추출
│   ├── extract_all_symbols.sh      # 전체 심볼 추출
│   ├── categorize_symbols.py       # 심볼 카테고리 분류
│   ├── extract_strings.sh          # 문자열 테이블 추출
│   ├── extract_otool_info.sh       # otool 정보 추출
│   └── classdump_xpc.sh           # XPC 서비스 분석
├── output/
│   ├── *_exports_raw.txt          # 각 프레임워크 raw export
│   ├── *_c_functions.txt          # C 함수 목록
│   ├── *_objc_classes.txt         # ObjC 클래스 목록
│   ├── *_strings_*.txt            # 문자열 테이블
│   ├── *_linked_libs.txt          # 링크된 라이브러리
│   ├── *_load_commands.txt        # 로드 커맨드
│   ├── *_otool_objc.txt           # otool ObjC 섹션
│   └── runtime_dump_output.txt    # 전체 runtime dump (92KB)
├── results/
│   ├── symbol_categories.txt      # 심볼 카테고리 분류 결과
│   └── hardware_candidates.txt    # 하드웨어 후보 심볼 (21개)
└── runtime_dump                   # 컴파일된 바이너리
```

---

## 7. 다음 단계로의 연결

Stage 2의 정적 분석으로 발견한 심볼과 클래스를 Stage 3 각 실험의 진입점으로 사용했다.

| Stage 3 실험 | Stage 2 결과물 활용 |
|--------------|---------------------|
| 실험 1: lldb 동적 추적 | ANEServices C 함수 9개 + ObjC 메서드 7개를 브레이크포인트 대상으로 사용 |
| 실험 2: Private API 직접 호출 | `_ANEInMemoryModel`, `_ANEInMemoryModelDescriptor`, `_ANERequest`, `_ANEIOSurfaceObject` 4개 클래스를 직접 사용 |
| 실험 3: C API 프로브 | ANEServices 22개 + ZinComputeProgram 23개 심볼을 dlsym 대상으로 사용 |
| 실험 4: IOSurface 데이터 흐름 | `_ANEIOSurfaceObject` 런타임 메서드 목록을 분석 대상으로 사용 |

Stage 3 결과는 `docs/stage3_results.md` 참조.
