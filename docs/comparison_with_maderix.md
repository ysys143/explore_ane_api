# 우리의 Stage 1-2 발견 vs maderix/ANE 비교 분석

## 1. 개요

### 1.1 두 프로젝트의 접근 방식 차이

우리의 Stage 1-2 탐색과 maderix/ANE 프로젝트는 Apple Neural Engine에 대해 근본적으로 다른 접근 방식을 취했다. 우리는 **관찰 기반 역공학(observational reverse engineering)** 방식으로, 시스템 프레임워크의 바이너리를 `nm`, `otool`, `strings`, ObjC 런타임 덤프 등의 도구로 분석하여 심볼과 클래스 구조를 추출했다. 이는 코드를 실행하지 않고 정적으로 "무엇이 존재하는가"를 파악하는 접근이다.

반면 maderix는 **직접 API 호출(direct API invocation)** 방식으로, 런타임 인트로스펙션(`objc_msgSend`, `NSClassFromString`)을 통해 private API를 실제로 호출하고, MIL 프로그램을 컴파일하고, ANE 하드웨어에서 실행하는 것까지 구현했다. 이는 "어떻게 동작하는가"를 실증적으로 밝히는 접근이다.

두 접근의 관계를 비유하면, 우리는 자동차의 설계도와 부품 목록을 확보한 것이고, maderix는 그 자동차를 실제로 시동 걸어 도로에서 주행한 것이다.

### 1.2 범위 차이

| 항목 | 우리 (Stage 1-2) | maderix/ANE |
|------|-------------------|-------------|
| **목표** | ANE 프레임워크 구조 매핑 | ANE에서 직접 훈련 실행 |
| **최종 산출물** | 심볼/클래스 목록, 카테고리 분류 | 작동하는 추론+훈련 코드 |
| **분석 깊이** | 프레임워크 7개, 심볼 488개+ 추출 | 핵심 클래스 4개의 완전한 API 사용법 |
| **실행 여부** | 런타임 덤프만 실행 (읽기 전용) | compile → load → eval 전체 파이프라인 |
| **하드웨어 접촉** | 없음 | ANE 직접 실행, 벤치마크, 훈련 루프 |

이 범위 차이는 의도된 것이다. 우리의 Stage 1-2는 탐색과 매핑 단계이며, maderix의 작업은 우리의 Stage 3-4에 해당하는 실행과 검증 단계에 해당한다.

---

## 2. 발견한 클래스/심볼 비교

### 2.1 우리가 발견한 것 중 maderix가 실제로 사용한 것

maderix의 `ane_bridge.m`에서 초기화 시 resolve하는 핵심 클래스는 정확히 4개다:

```objc
// ane_bridge.m:44-47
g_ANEDesc  = NSClassFromString(@"_ANEInMemoryModelDescriptor");
g_ANEInMem = NSClassFromString(@"_ANEInMemoryModel");
g_ANEReq   = NSClassFromString(@"_ANERequest");
g_ANEIO    = NSClassFromString(@"_ANEIOSurfaceObject");
```

이 4개 클래스 모두 우리의 `AppleNeuralEngine_objc_classes.txt`에서 발견되었다:

| maderix 사용 클래스 | 우리 추출 파일 | 우리 런타임 덤프 위치 | 발견 여부 |
|---------------------|---------------|---------------------|----------|
| `_ANEInMemoryModelDescriptor` | `AppleNeuralEngine_objc_classes.txt:12` | `runtime_dump_output.txt:1107` | **발견** |
| `_ANEInMemoryModel` | `AppleNeuralEngine_objc_classes.txt:11` | `runtime_dump_output.txt:1554` | **발견** |
| `_ANERequest` | `AppleNeuralEngine_objc_classes.txt:27` | `runtime_dump_output.txt:1816` | **발견** |
| `_ANEIOSurfaceObject` | `AppleNeuralEngine_objc_classes.txt:14` | `runtime_dump_output.txt:1294` | **발견** |

특히 주목할 점은, 우리의 런타임 덤프가 maderix가 사용하는 **정확한 selector들까지 포착**했다는 것이다:

```
// 우리 runtime_dump_output.txt:1126에서 추출한 클래스 메서드
+ modelWithMILText:weights:optionsPlist:        // maderix ane_bridge.m:94에서 호출
+ modelWithNetworkDescription:weights:optionsPlist:

// 우리 runtime_dump_output.txt:1600에서 추출한 클래스 메서드
+ inMemoryModelWithDescriptor:                  // maderix ane_bridge.m:102에서 호출
```

maderix가 사용하는 `_ANEInMemoryModel`의 핵심 인스턴스 메서드들도 우리 덤프에 모두 존재한다:

```
// 우리 runtime_dump에서 추출 (좌) → maderix 실제 사용 (우)
compileWithQoS:options:error:     → ane_bridge.m:132 (QoS=21)
loadWithQoS:options:error:        → ane_bridge.m:141 (QoS=21)
evaluateWithQoS:options:request:error: → ane_bridge.m:227 (QoS=21)
unloadWithQoS:error:              → ane_bridge.m:254 (QoS=21)
hexStringIdentifier               → ane_bridge.m:110
```

우리의 `hardware_candidates.txt`에서 선정한 21개 하드웨어 접근 후보 심볼과 maderix의 실제 API 호출을 비교하면:

| hardware_candidates.txt 심볼 | maderix 사용 여부 | 비고 |
|------------------------------|-------------------|------|
| `_ANEDeviceController` | 미사용 | maderix는 ObjC 레벨에서 접근 |
| `_ANEDeviceInfo` | 미사용 | 디바이스 정보 조회 불필요 |
| `_ANEInputBuffersReady` | 미사용 | IOSurface 직접 조작으로 대체 |
| `ANEServices::DeviceOpen` | 미사용 | `_ANEInMemoryModel`이 내부 처리 |
| `ANEServices::DeviceClose` | 미사용 | `_ANEInMemoryModel`이 내부 처리 |
| `ANEServices::ProgramCreate` | 미사용 | `compileWithQoS:`가 내부 호출 |
| `ANEServices::ProgramInputsReady` | 미사용 | IOSurface Lock/Unlock으로 대체 |
| `ANECompiler::ANECCompile*` | 미사용 | MIL 텍스트 → `modelWithMILText:`로 대체 |

핵심 발견: 우리가 하드웨어 후보로 선정한 21개 심볼 중 maderix가 **직접적으로 사용한 것은 하나도 없다**. 그 이유는 maderix가 C 레벨(ANEServices)이 아닌 ObjC 레벨(`_ANEInMemoryModel`)에서 접근하기 때문이다. ObjC 레벨 클래스가 내부적으로 이 C 함수들을 호출하는 구조다.

### 2.2 우리가 발견했지만 maderix가 사용하지 않은 것

우리가 추출한 상당량의 심볼은 maderix가 사용하지 않는 더 낮은 추상화 레벨의 API들이다:

**ANEServices C API (22개 함수)**

```
// ANEServices_c_functions.txt에서 추출
_ANEServicesDeviceOpen
_ANEServicesDeviceClose
_ANEServicesProgramCreate
_ANEServicesProgramDestroy
_ANEServicesProgramPrepare
_ANEServicesProgramInputsReady
_ANEServicesProgramProcessRequestDirect
_ANEServicesProgramOutputSetEnqueue
_ANEServicesProgramMemoryMapRequest
_ANEServicesProgramMemoryUnmapRequest
... (22개)
```

이 함수들은 `_ANEInMemoryModel` 클래스의 내부 구현에서 호출되는 저수준 C API다. maderix는 ObjC 래퍼 레벨에서 작업하므로 이 함수들을 직접 호출할 필요가 없었다.

**ANECompiler C API (138개 함수)**

```
// ANECompiler_c_functions.txt에서 추출 (일부)
_ANECCompile
_ANECCompileJIT
_ANECCompileOffline
_ANECCompileOnline
_ANECConvLayerDescInitialize
_ANECMatrixMultLayerDescInitialize
_ANECSDPALayerDescInitialize
_ANECSoftmaxLayerDescInitialize
... (138개)
```

이 함수들은 ANE 컴파일러의 내부 레이어 서술자(layer descriptor) 초기화 함수들이다. maderix는 MIL 텍스트를 통해 간접적으로 이 컴파일러를 사용하며, 직접 C API를 호출하지 않는다.

**이 차이의 의미**: 우리가 발견한 C 레벨 API들은 Apple의 내부 구현 계층이다. ANE 접근에는 최소 3개의 추상화 레벨이 존재한다:

```
[Level 3] CoreML (MLModel)                     ← 공개 API
[Level 2] _ANEInMemoryModel / _ANEClient       ← maderix가 사용하는 레벨
[Level 1] ANEServices C API                     ← 우리가 발견한 레벨
[Level 0] IOKit / 커널 드라이버                   ← ANEDeviceController 레벨
```

maderix는 Level 2에서 작업하며, 우리는 Level 1-2의 심볼을 모두 추출했다. Level 1 직접 접근은 더 세밀한 제어가 가능하지만, Level 2에서 이미 충분한 기능을 제공한다.

### 2.3 maderix가 사용했지만 우리가 놓친 것

우리의 심볼 추출에서 **클래스와 메서드 시그니처는 모두 포착**했으나, 다음과 같은 **운용 지식(operational knowledge)** 은 정적 분석으로 알 수 없었다:

**1. MIL 텍스트 IR 포맷**

maderix의 `mil_dynamic.h`에서 밝힌 MIL 프로그램의 텍스트 형식:

```
// mil_dynamic.h:8-11 — MIL 프로그램 헤더
program(1.3)
[buildInfo = dict<string, string>({
    {"coremlc-component-MIL", "3510.2.1"},
    {"coremlc-version", "3505.4.1"},
    {"coremltools-component-milinternal", ""},
    {"coremltools-version", "9.0"}
})]
{
    func main<ios18>(tensor<fp16, [1, 256, 1, 64]> x) {
        // MIL 연산들...
        tensor<fp16, [1,1,256,64]> xn2 = reshape(shape=r2, x=xn);
        tensor<fp16, [1,1,64,256]> xnt = transpose(perm=pm, x=xn2);
        tensor<fp16, [1,1,64,256]> qm = matmul(transpose_x=bF, transpose_y=bF, x=xnt, y=Wq2);
    } -> (output_var);
}
```

우리의 Stage 2에서 `MilAneflow` 프레임워크를 발견했으나, 버전 번호 심볼 2개(`_MilAneflowVersionNumber`, `_MilAneflowVersionString`)만 추출했을 뿐, MIL의 실제 텍스트 IR 구문은 전혀 파악하지 못했다. 또한 `ANECompilerService_strings_config.txt`에서 `kANEFModelMILValue`라는 키를 발견했는데, 이것이 MIL 모델 타입을 지정하는 키라는 것을 maderix를 통해 확인할 수 있다.

**2. IOSurface 기반 데이터 전송 패턴**

```objc
// maderix io.h:6-11 — IOSurface 생성 패턴
static IOSurfaceRef make_surface(size_t bytes) {
    return IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (id)kIOSurfaceWidth:@(bytes), (id)kIOSurfaceHeight:@1,
        (id)kIOSurfaceBytesPerElement:@1, (id)kIOSurfaceBytesPerRow:@(bytes),
        (id)kIOSurfaceAllocSize:@(bytes), (id)kIOSurfacePixelFormat:@0});
}
```

IOSurface를 1차원 바이트 버퍼로 생성하는 이 패턴은 정적 심볼 분석으로는 알 수 없는 것이다. 우리는 `_ANEIOSurfaceObject`의 존재와 `objectWithIOSurface:` 셀렉터를 발견했지만, 실제 IOSurface 파라미터 구성 방법은 모르고 있었다.

**3. Weight Blob 바이너리 포맷**

```c
// maderix ane_bridge.m:293-297 — FP16 weight blob 구조
// 128바이트 헤더:
buf[0] = 0x01; buf[4] = 0x02;                    // 타입 플래그
buf[64] = 0xEF; buf[65] = 0xBE;                   // 매직넘버 (리틀엔디안)
buf[66] = 0xAD; buf[67] = 0xDE;                   // 0xDEADBEEF 변형 = 0xEFBEADDE
buf[68] = 0x01;                                    // 버전
*(uint32_t*)(buf + 72) = wsize;                    // 데이터 크기
*(uint32_t*)(buf + 80) = 128;                      // 헤더 크기
// 이후 FP16 데이터
```

```c
// maderix ane_bridge.m:337-341 — INT8 weight blob 구조
// 64바이트 헤더:
buf[0] = 0xEF; buf[1] = 0xBE; buf[2] = 0xAD; buf[3] = 0xDE;  // 매직넘버
buf[4] = 0x01;                                                   // 버전
buf[10] = 0x08;                                                  // 8-bit 마커
// 이후 INT8 데이터
```

이 바이너리 포맷은 우리의 `strings` 추출이나 심볼 분석으로는 절대 알 수 없는 정보다. maderix는 컴파일된 모델의 weight 파일을 역분석하여 이 포맷을 밝혀냈다.

**4. QoS 파라미터 값 21**

maderix의 모든 ANE API 호출에서 QoS(Quality of Service) 파라미터로 `21`을 사용한다:

```objc
// ane_bridge.m:132-133
((BOOL(*)(id,SEL,unsigned int,id,NSError**))objc_msgSend)(
    mdl, @selector(compileWithQoS:options:error:), 21, @{}, &e);
```

우리는 `compileWithQoS:options:error:` 셀렉터의 존재를 발견했지만, 적절한 QoS 값이 21이라는 것은 런타임 실험 없이는 알 수 없었다.

**5. 임시 디렉토리 선점(pre-population) 패턴**

```objc
// maderix ane_bridge.m:110-115 — hexStringIdentifier 기반 임시 경로 선점
id hx = ((id(*)(id,SEL))objc_msgSend)(mdl, @selector(hexStringIdentifier));
NSString *td = [NSTemporaryDirectory() stringByAppendingPathComponent:hx];
[fm createDirectoryAtPath:[td stringByAppendingPathComponent:@"weights"]
    withIntermediateDirectories:YES attributes:nil error:nil];
[milData writeToFile:[td stringByAppendingPathComponent:@"model.mil"] atomically:YES];
```

`_ANEInMemoryModel`이 컴파일 시 `hexStringIdentifier`를 기반으로 임시 디렉토리를 찾는다는 사실, 그리고 그 디렉토리에 `model.mil`과 `weights/` 폴더가 미리 존재해야 한다는 사실은 런타임 실험으로만 알 수 있는 중요한 구현 세부사항이다. 우리 덤프에서 `hexStringIdentifier` 메서드의 존재는 확인했으나 이 용도는 파악하지 못했다.

---

## 3. ANE 실행 파이프라인 비교

### 3.1 우리가 추론한 파이프라인

Stage 2의 `symbol_categories.txt`에서 ANEServices 심볼을 분류하여 다음과 같은 C 레벨 라이프사이클을 추론했다:

```
[추론한 ANEServices 라이프사이클]
DeviceOpen → DeviceUpdateParameters → ProgramCreate → ProgramPrepare
→ ProgramInputsReady → ProgramProcessRequestDirect → ProgramOutputSetEnqueue
→ ProgramDestroy → DeviceClose
```

이 추론은 함수 이름의 의미론적 분석에 기반한 것이며, 실제 호출 순서를 검증하지는 못했다. 또한 ObjC 레벨의 `_ANEInMemoryModel` 파이프라인은 런타임 덤프에서 메서드 목록만 확인했을 뿐, 호출 순서나 파라미터는 추론하지 못했다.

### 3.2 maderix가 밝힌 실제 파이프라인

maderix의 `ane_bridge.m`이 밝힌 실제 ObjC 레벨 파이프라인은 다음과 같다:

```
[maderix가 밝힌 실제 파이프라인: _ANEInMemoryModel 기반]

1. 초기화 (Framework 로드)
   dlopen("AppleNeuralEngine.framework")
   NSClassFromString(@"_ANEInMemoryModelDescriptor")
   NSClassFromString(@"_ANEInMemoryModel")
   NSClassFromString(@"_ANERequest")
   NSClassFromString(@"_ANEIOSurfaceObject")

2. 모델 서술자 생성
   [_ANEInMemoryModelDescriptor modelWithMILText:weights:optionsPlist:]
   - milText: MIL 프로그램의 NSData
   - weights: {@"@model_path/weights/name.bin": {offset, data}} 딕셔너리
   - optionsPlist: nil (기본 옵션)

3. In-Memory 모델 생성
   [_ANEInMemoryModel inMemoryModelWithDescriptor:]
   → hexStringIdentifier로 임시 디렉토리 생성
   → model.mil, weights/*.bin 파일 선점

4. 컴파일
   [model compileWithQoS:21 options:@{} error:]
   → ANECompilerService를 통해 MIL → ANE 바이너리 변환

5. 로드
   [model loadWithQoS:21 options:@{} error:]
   → ANE 하드웨어에 프로그램 적재
   → 실패 시 100ms 후 재시도 (슬롯 회수 대기)

6. IOSurface 생성 및 Request 구성
   IOSurfaceCreate(1D 바이트 버퍼)
   [_ANEIOSurfaceObject objectWithIOSurface:]
   [_ANERequest requestWithInputs:inputIndices:outputs:outputIndices:
                     weightsBuffer:perfStats:procedureIndex:]

7. 실행 (반복)
   IOSurfaceLock → memcpy(입력 데이터) → IOSurfaceUnlock
   [model evaluateWithQoS:21 options:@{} request:error:]
   IOSurfaceLock → memcpy(출력 읽기) → IOSurfaceUnlock

8. 정리
   [model unloadWithQoS:21 error:]
   CFRelease(IOSurface들)
   임시 디렉토리 삭제
```

이 파이프라인의 핵심 코드를 `ane_bridge.m`에서 직접 인용하면:

```objc
// Step 2: 모델 서술자 생성 (ane_bridge.m:94-96)
id desc = ((id(*)(Class,SEL,id,id,id))objc_msgSend)(
    g_ANEDesc, @selector(modelWithMILText:weights:optionsPlist:),
    milData, wdict.count > 0 ? wdict : @{}, nil);

// Step 3: In-Memory 모델 생성 (ane_bridge.m:102-103)
id mdl = ((id(*)(Class,SEL,id))objc_msgSend)(
    g_ANEInMem, @selector(inMemoryModelWithDescriptor:), desc);

// Step 4: 컴파일 (ane_bridge.m:132-133)
((BOOL(*)(id,SEL,unsigned int,id,NSError**))objc_msgSend)(
    mdl, @selector(compileWithQoS:options:error:), 21, @{}, &e);

// Step 5: 로드 (ane_bridge.m:141-142)
((BOOL(*)(id,SEL,unsigned int,id,NSError**))objc_msgSend)(
    mdl, @selector(loadWithQoS:options:error:), 21, @{}, &e);

// Step 6: Request 구성 (ane_bridge.m:194-197)
k->request = ((id(*)(Class,SEL,id,id,id,id,id,id,id))objc_msgSend)(
    g_ANEReq,
    @selector(requestWithInputs:inputIndices:outputs:outputIndices:
              weightsBuffer:perfStats:procedureIndex:),
    wIns, iIdx, wOuts, oIdx, nil, nil, @0);

// Step 7: 실행 (ane_bridge.m:227-229)
((BOOL(*)(id,SEL,unsigned int,id,id,NSError**))objc_msgSend)(
    kernel->model, @selector(evaluateWithQoS:options:request:error:),
    21, @{}, kernel->request, &e);
```

### 3.3 두 파이프라인의 관계

우리가 추론한 ANEServices C 레벨 파이프라인과 maderix가 사용한 ObjC 레벨 파이프라인은 **계층적 관계**에 있다. `_ANEInMemoryModel`은 내부적으로 `_ANEClient`를 통해 ANEServices C 함수들을 호출한다:

```
[ObjC 레벨 — maderix가 사용]                [C 레벨 — 우리가 추론]
_ANEInMemoryModel
  ├─ compileWithQoS:   ─────────────────→  ANECompiler (MIL → IR)
  │                                          └→ _ANECCompile / _ANECCompileOnline
  ├─ loadWithQoS:      ─────────────────→  _ANEClient.loadModel:
  │                                          └→ _ANEServicesProgramCreate
  │                                          └→ _ANEServicesProgramPrepare
  ├─ evaluateWithQoS:  ─────────────────→  _ANEClient.evaluateWithModel:
  │                                          └→ _ANEServicesProgramInputsReady
  │                                          └→ _ANEServicesProgramProcessRequestDirect
  └─ unloadWithQoS:    ─────────────────→  _ANEClient.unloadModel:
                                             └→ _ANEServicesProgramDestroy
                                             └→ _ANEServicesDeviceClose
```

이 관계의 근거는 우리의 런타임 덤프에서 확인할 수 있다:

```
// runtime_dump_output.txt:1602 — _ANEInMemoryModel의 sharedConnection 프로퍼티
@property sharedConnection; // T@"_ANEClient",R,N,V_sharedConnection
```

`_ANEInMemoryModel`이 `_ANEClient` 인스턴스를 `sharedConnection`으로 보유하고, `_ANEClient`가 XPC를 통해 ANEServices 데몬과 통신하는 구조로 추정된다. 이는 우리의 Stage 2에서 `_ANEDaemonConnection` 클래스를 발견한 것과 일치한다.

---

## 4. 데이터 포맷 비교

### 4.1 MIL 프로그램 포맷

maderix의 `mil_dynamic.h`는 ANE에서 직접 실행 가능한 MIL(Model Intermediate Language) 텍스트 IR의 완전한 구문을 밝혀냈다. 이것은 이 프로젝트의 가장 핵심적인 기여 중 하나다.

**MIL 프로그램의 기본 구조:**

```
program(1.3)                                    // MIL 버전
[buildInfo = dict<string, string>({...})]       // 빌드 메타데이터
{
    func main<ios18>(                            // 함수 선언 (타겟 플랫폼)
        tensor<fp16, [1, 256, 1, 320]> x         // 입력 텐서 (타입, 형상)
    ) {
        // 상수 정의
        tensor<int32, [4]> ba = const()[name=string("ba"), val=tensor<int32, [4]>([0,0,0,0])];

        // 텐서 연산
        tensor<fp16, [1,256,1,256]> act = slice_by_size(x=x, begin=ba, size=sa);
        tensor<fp16, [1,1,256,256]> a2 = reshape(shape=ra, x=act);
        tensor<fp16, [1,1,256,256]> a3 = transpose(perm=pm, x=a2);
        tensor<fp16, [1,1,256,64]> yh = matmul(transpose_x=bF, transpose_y=bF, x=a3, y=W);

        // 활성화 함수
        tensor<fp16, ...> s = sigmoid(x=g1);
        tensor<fp16, ...> sf = softmax(axis=3, x=scores);

        // 리듀스 연산
        tensor<fp16, ...> ss = reduce_sum(axes=aidx, keep_dims=kd, x=sq);
    } -> (output_var);                           // 출력 지정
}
```

**maderix가 사용한 주요 MIL 연산:**

| MIL 연산 | 용도 | maderix 사용 위치 |
|----------|------|-------------------|
| `matmul` | 행렬 곱셈 (QKV projection, FFN) | mil_dynamic.h:31 |
| `conv` | 컨볼루션 (linear layer로 활용) | inmem_bench.m |
| `softmax` | 어텐션 스코어 정규화 | mil_dynamic.h (SDPA 내) |
| `sigmoid` | SiLU 활성화의 일부 | mil_dynamic.h (FFN 내) |
| `slice_by_size` | 동적 가중치 분리 | mil_dynamic.h:18-23 |
| `reshape` | 텐서 형상 변환 | mil_dynamic.h:24-25 |
| `transpose` | 차원 전치 | mil_dynamic.h:26-27 |
| `reduce_sum` | RMSNorm 연산 | mil_dynamic.h |
| `mul` / `add` / `sub` | 원소별 연산 | mil_dynamic.h |
| `concat` | 텐서 결합 (forward taps) | mil_dynamic.h |
| `constexpr_affine_dequantize` | INT8 가중치 역양자화 | ane_int8_bench.m |
| `quantize` / `dequantize` | INT8 활성화 양자화 | ane_int8_bench.m |

**우리의 관련 발견과의 차이:**

우리의 Stage 2에서 MIL 관련 발견은 극히 제한적이었다:

```
// symbol_categories.txt — MilAneflow 프레임워크
Framework: MilAneflow
Total symbols: 2
  [Compiler] (2 symbols)
    _MilAneflowVersionNumber
    _MilAneflowVersionString
```

또한 `ANECompilerService_exports.txt`에서 MIL 관련 클래스를 발견했다:

```
_OBJC_CLASS_$__ANEMILCompiler      // MIL 컴파일러 클래스
_OBJC_CLASS_$__ANEMLIRCompiler     // MLIR 컴파일러 클래스
_kANEFModelMILValue                // MIL 모델 타입 값
```

그리고 `NeuralNetworks` 프레임워크에서 MIL 프로그램 빌더 관련 클래스들을 발견했다:

```
// symbol_categories.txt — NeuralNetworks 프레임워크
SNNMILContext
SNNMILProgram
SNNMILProgramBuilder
SNNMILFunction
SNNMILFunctionBuilder
SNNMILOperation
SNNMILValue
```

이 `SNNMIL*` 클래스들은 프로그래밍 방식으로 MIL 프로그램을 구성하는 API인데, maderix는 이를 사용하지 않고 MIL 텍스트를 직접 문자열로 생성하는 방식을 선택했다. 이는 텍스트 기반 접근이 더 간단하고 디버깅하기 쉽기 때문으로 보인다.

### 4.2 IOSurface 텐서 레이아웃

maderix가 밝힌 ANE의 텐서 메모리 레이아웃은 **채널-우선(channel-first)** `[1, C, 1, S]` 형식이다:

```
// io.h:52 — IOSurface I/O (channel-first [C,S] layout, fp16 on surface)
[1, channels, 1, spatial]

예시: 256차원 임베딩, 64 시퀀스 길이
→ [1, 256, 1, 64] 형상의 fp16 텐서
→ IOSurface 바이트 크기: 256 * 64 * 2 = 32,768 bytes
```

IOSurface 생성 파라미터 상세:

```objc
// maderix ane_bridge.m:60-68 — IOSurface를 1D 바이트 버퍼로 생성
IOSurfaceCreate(@{
    kIOSurfaceWidth:          @(bytes),    // 전체 바이트 크기
    kIOSurfaceHeight:         @1,          // 항상 1
    kIOSurfaceBytesPerElement: @1,         // 1바이트 단위
    kIOSurfaceBytesPerRow:    @(bytes),    // 행당 바이트 = 전체 크기
    kIOSurfaceAllocSize:      @(bytes),    // 할당 크기
    kIOSurfacePixelFormat:    @0           // raw 바이트 (픽셀 포맷 없음)
});
```

maderix의 **동적 가중치 패킹** 기법이 특히 주목할 만하다. 활성화(activation)와 가중치(weight)를 하나의 IOSurface spatial 차원에 나란히 패킹한다:

```
// io.h:79-89 — 동적 가중치 패킹
// 입력 IOSurface 레이아웃: [1, IC, 1, SEQ + OC]
//   spatial[0:SEQ]     = 활성화 텐서 [IC, SEQ]
//   spatial[SEQ:SEQ+OC] = 가중치 행렬 [IC, OC]

static void io_write_dyn(IOSurfaceRef s, const float *act, int ic, int seq,
                         const float *W, int oc) {
    int sp = seq + oc;
    _Float16 *buf = (_Float16*)IOSurfaceGetBaseAddress(s);
    for (int d = 0; d < ic; d++) {
        cvt_f32_f16(buf + d*sp, act + d*seq, seq);          // 활성화
        cvt_f32_f16(buf + d*sp + seq, W + d*oc, oc);        // 가중치
    }
}
```

이 패킹 기법 덕분에 가중치 변경 시 재컴파일 없이 IOSurface만 업데이트하면 된다. 이것이 maderix의 "dynamic weight" 훈련 파이프라인의 핵심이다.

### 4.3 Weight Blob 포맷

maderix가 역공학한 ANE weight blob 포맷은 두 가지가 있다:

**FP16 Weight Blob (128바이트 헤더)**

```
오프셋   크기    값/설명
──────────────────────────────────
0x00     1       0x01 (타입 플래그)
0x04     1       0x02 (데이터 타입: FP16)
0x40     4       0xEFBEADDE (매직넘버, 리틀엔디안)
0x44     1       0x01 (버전)
0x48     4       데이터 크기 (바이트)
0x50     4       128 (헤더 크기)
0x80~    가변     FP16 가중치 데이터
```

```c
// ane_bridge.m:286-307 — FP16 blob 생성 코드
uint8_t *ane_bridge_build_weight_blob(const float *src, int rows, int cols, size_t *out_len) {
    int wsize = rows * cols * 2; // fp16
    int total = 128 + wsize;
    uint8_t *buf = (uint8_t *)calloc(total, 1);
    buf[0] = 0x01; buf[4] = 0x02;
    buf[64] = 0xEF; buf[65] = 0xBE; buf[66] = 0xAD; buf[67] = 0xDE;
    buf[68] = 0x01;
    *(uint32_t*)(buf + 72) = wsize;
    *(uint32_t*)(buf + 80) = 128;
    _Float16 *fp16 = (_Float16 *)(buf + 128);
    for (int i = 0; i < rows * cols; i++)
        fp16[i] = (_Float16)src[i];
    *out_len = total;
    return buf;
}
```

**INT8 Weight Blob (64바이트 헤더)**

```
오프셋   크기    값/설명
──────────────────────────────────
0x00     4       0xEFBEADDE (매직넘버)
0x04     1       0x01 (버전)
0x0A     1       0x08 (8-bit 원소 마커)
0x40~    가변     INT8 가중치 데이터
```

```c
// ane_bridge.m:330-344 — INT8 blob 생성 코드
uint8_t *ane_bridge_build_weight_blob_int8(const int8_t *src, int rows, int cols, size_t *out_len) {
    int wsize = rows * cols;  // 1 byte per int8
    int total = 64 + wsize;   // 64-byte header
    uint8_t *buf = (uint8_t *)calloc(total, 1);
    buf[0] = 0xEF; buf[1] = 0xBE; buf[2] = 0xAD; buf[3] = 0xDE;
    buf[4] = 0x01;
    buf[10] = 0x08;  // 8-bit element marker
    memcpy(buf + 64, src, wsize);
    *out_len = total;
    return buf;
}
```

이 바이너리 포맷 정보는 우리의 정적 분석에서는 전혀 추출할 수 없는 것이었다. 우리가 `strings`로 추출한 설정 키 중 `kANEFConstantSurfaceIDKey`, `kANEFConstantSurfaceAlignmentKey` 같은 것들이 이 weight blob 처리와 관련된 것으로 보이지만, 실제 바이너리 구조와의 매핑은 불가능했다.

---

## 5. 우리 Stage 1-2의 정확성 평가

### 5.1 정확하게 맞힌 것

**ANE 프레임워크 스택 식별**: Stage 1에서 식별한 핵심 ANE 프레임워크 3개가 정확했다.

```
// ane_libs.txt — 우리가 식별한 핵심 ANE 라이브러리
/System/Library/PrivateFrameworks/ANECompiler.framework    ← 정확 (MIL 컴파일)
/System/Library/PrivateFrameworks/ANEServices.framework    ← 정확 (하드웨어 통신)
/System/Library/PrivateFrameworks/AppleNeuralEngine.framework ← 정확 (핵심 런타임)
```

maderix는 `AppleNeuralEngine.framework`만 직접 로드하지만, 이 프레임워크가 내부적으로 ANECompiler와 ANEServices를 사용한다.

**핵심 ObjC 클래스 34개 추출**: `AppleNeuralEngine_objc_classes.txt`에서 추출한 34개 클래스 중 maderix가 사용하는 4개 핵심 클래스를 모두 포함했다.

**XPC 서비스 구조 파악**: `ANECompilerService`가 XPC 기반 컴파일 서비스라는 추론이 정확했다. `ServiceDelegate` 클래스와 `_ANECompilerService` 클래스의 존재가 이를 뒷받침한다.

**컴파일러 입력 타입 식별**: `ANECompilerService_strings_config.txt`에서 발견한 모델 타입들이 정확했다:

```
kANEFModelMIL        ← maderix가 사용하는 MIL 모델 타입
kANEFModelMLIR       ← MLIR 모델 타입
kANEFModelCoreML     ← CoreML 모델 타입
kANEFModelPreCompiled ← 사전 컴파일된 모델 타입
kANEFModelANECIR     ← ANE 내부 IR 타입
kANEFModelLLIRBundle ← 저수준 IR 번들 타입
```

### 5.2 부분적으로 맞힌 것

**파이프라인 구조 추론**: ANEServices의 함수 이름으로 추론한 `DeviceOpen → ProgramCreate → ... → DeviceClose` 라이프사이클의 **방향은 맞았으나**, 실제로 사용자가 직접 호출하는 것은 ObjC 레벨의 `compile → load → eval → unload`이며, C 레벨은 내부 구현이다.

**심볼 카테고리 분류**: `symbol_categories.txt`에서 수행한 카테고리 분류(Compiler, Device/Hardware, Memory/Data, Model, Runtime/Execution)는 대체로 적절했으나, 실제 사용 패턴에서의 중요도 순위는 다를 수 있다. 예를 들어 Memory/Data 카테고리의 `_ANEInMemoryModel`과 `_ANEInMemoryModelDescriptor`가 사실상 전체 파이프라인의 진입점인데, 카테고리명이 그 중요성을 충분히 반영하지 못한다.

**ML 프레임워크 의존성**: `ml_libs.txt`에서 Espresso, MIL, ODIE 등의 ML 프레임워크를 식별한 것이 맞았지만, maderix가 이들을 우회하고 직접 `_ANEInMemoryModel`에 접근한다는 점에서, 이 프레임워크들은 CoreML 경로에서만 관련된다.

### 5.3 놓친 것

| 놓친 항목 | 발견 불가 이유 | 중요도 |
|-----------|---------------|--------|
| `_ANEInMemoryModelDescriptor`의 핵심 역할 | 정적 분석으로는 클래스 간 호출 순서를 알 수 없음 | **최고** |
| MIL 텍스트 기반 컴파일 경로 | MIL 구문은 프레임워크 바이너리에 포함되지 않음 | **최고** |
| IOSurface 데이터 전송 메커니즘 | 파라미터 값은 런타임에서만 확인 가능 | **최고** |
| Weight blob 바이너리 포맷 (매직넘버 0xEFBEADDE) | 바이너리 포맷은 파일 역분석 필요 | **높음** |
| QoS 파라미터 값 (21) | 런타임 실험에서만 유효 값 확인 가능 | **중간** |
| hexStringIdentifier 기반 임시 디렉토리 규약 | 런타임 동작 관찰 필요 | **중간** |
| 동적 가중치 패킹 기법 | 이것은 maderix의 독창적 기법 | **높음** |
| ~119 컴파일 제한 및 exec() 우회 | 대규모 실험에서만 발견 가능 | **중간** |
| 단일 입력 제약 (0x1d 에러) | 런타임 에러 경험 필요 | **중간** |

---

## 6. Stage 3-4 계획에 대한 시사점

### 6.1 maderix 발견을 바탕으로 Stage 3에서 집중해야 할 영역

maderix가 이미 밝힌 핵심 API 경로를 재발견할 필요 없이, 다음 영역에 집중해야 한다:

1. **maderix 파이프라인 재현 및 검증** (최우선): `ane_bridge.m`의 compile→load→eval 체인을 우리 환경에서 재현하여 기본적인 ANE 접근이 동작하는지 확인한다. 이는 모든 후속 실험의 전제조건이다.

2. **MIL IR 연산 범위 탐색**: maderix가 사용한 `matmul`, `conv`, `softmax`, `sigmoid`, `reduce_sum` 외에 ANE에서 지원하는 다른 MIL 연산들을 실험한다. 우리가 발견한 `_ANECSDPALayerDescInitialize`, `_ANECLayerNormLayerDescInitialize` 등의 ANECompiler 심볼이 추가 연산 지원의 힌트가 될 수 있다.

3. **ANEServices C API 직접 접근 실험**: maderix가 사용하지 않은 Level 1 (ANEServices C API)에 직접 접근을 시도한다. `_ANEServicesProgramCreate`부터 `_ANEServicesProgramProcessRequestDirect`까지의 C 함수를 직접 호출하여, ObjC 래퍼를 거치지 않는 더 세밀한 제어가 가능한지 검증한다.

### 6.2 우리만의 독자적 기여 가능 영역

1. **ANEServices C API 레벨 문서화**: maderix가 다루지 않은 C 레벨 API의 함수 시그니처, 파라미터, 반환값을 역공학한다. 우리가 이미 22개 함수를 식별했으므로, 이를 실제로 호출하여 동작을 문서화할 수 있다.

2. **ZinComputeProgram 인터페이스 분석**: ANEServices에서 발견한 `_ZinComputeProgram*` 함수군(19개)은 ANE 하드웨어의 프로그램 실행 모델을 나타내는 저수준 인터페이스다. 이를 분석하면 ANE의 스레딩 모델(`GetANEThreadFlavor`, `GetProcedureTDCount`)과 스케줄링 메커니즘을 이해할 수 있다.

3. **컴파일러 내부 구조 분석**: 우리가 발견한 138개 ANECompiler C 함수에는 각 레이어 타입별 서술자 초기화 함수가 포함되어 있다. 이를 통해 ANE 하드웨어가 네이티브로 지원하는 연산의 전체 목록과 각 연산의 파라미터 공간을 문서화할 수 있다.

4. **다중 프로시저 실행**: maderix는 `procedureIndex: @0`으로 단일 프로시저만 사용하지만, 우리가 발견한 `_ANEServicesProgramChainingPrepare`, `_ANEServicesProgramChainingSetActiveProcedure` 함수들은 프로시저 체이닝이 가능함을 시사한다.

### 6.3 추천 실험 목록

| 우선순위 | 실험 | 기대 결과 |
|---------|------|----------|
| P0 | maderix inmem_basic.m 재현 | ANE 접근 기본 경로 확인 |
| P0 | 단순 matmul MIL 프로그램 작성 및 실행 | MIL IR 이해도 검증 |
| P1 | ANECompiler 레이어별 MIL 연산 지원 범위 테스트 | 지원 연산 전체 카탈로그 |
| P1 | IOSurface fp16 직접 I/O 벤치마크 | 데이터 전송 오버헤드 측정 |
| P2 | ANEServices C API 직접 호출 | Level 1 접근 가능성 검증 |
| P2 | ZinComputeProgram 스레딩 모델 분석 | ANE 내부 실행 모델 이해 |
| P3 | 프로시저 체이닝 실험 | 멀티-커널 파이프라인 최적화 |
| P3 | _ANEDeviceController 직접 접근 | Level 0 하드웨어 제어 가능성 |

---

## 7. 기술적 세부 비교 테이블

### 7.1 프레임워크별 비교

| 프레임워크 | 우리가 발견한 심볼 수 | maderix 사용 여부 | 사용 방식 |
|-----------|---------------------|-------------------|----------|
| AppleNeuralEngine | 42 | **직접 사용** | dlopen + NSClassFromString으로 4개 클래스 접근 |
| ANECompiler | 137 | 간접 사용 | `compileWithQoS:`가 내부적으로 호출 |
| ANECompilerService | 79 | 간접 사용 | XPC를 통한 컴파일 서비스 |
| ANEServices | 46 | 간접 사용 | `_ANEClient`가 내부적으로 호출 |
| ANEStorageMaintainer | 12 | 미사용 | 모델 캐시 관리 (in-memory 경로에서 불필요) |
| Espresso | 170 | 미사용 | CoreML 경로에서만 사용 |
| MilAneflow | 2 | 미사용 | 내부 MIL 변환 |
| NeuralNetworks | 22 | 미사용 | SNN MIL 빌더 API (maderix는 텍스트 직접 생성) |

### 7.2 핵심 API별 비교

| API (셀렉터/함수) | 우리 발견 | maderix 사용 | 파라미터 세부 |
|-------------------|----------|-------------|-------------|
| `modelWithMILText:weights:optionsPlist:` | runtime_dump:1126 | ane_bridge.m:94 | milData=NSData, weights=NSDictionary, options=nil |
| `inMemoryModelWithDescriptor:` | runtime_dump:1600 | ane_bridge.m:102 | desc=_ANEInMemoryModelDescriptor |
| `compileWithQoS:options:error:` | runtime_dump:1580 | ane_bridge.m:132 | QoS=21, options=@{} |
| `loadWithQoS:options:error:` | runtime_dump:1574 | ane_bridge.m:141 | QoS=21, options=@{} |
| `evaluateWithQoS:options:request:error:` | runtime_dump:1573 | ane_bridge.m:227 | QoS=21, options=@{}, request=_ANERequest |
| `unloadWithQoS:error:` | runtime_dump:1575 | ane_bridge.m:254 | QoS=21 |
| `hexStringIdentifier` | runtime_dump:1576 | ane_bridge.m:110 | 임시 디렉토리 경로 결정 |
| `objectWithIOSurface:` | runtime_dump:1308 | ane_bridge.m:183 | IOSurfaceRef 래핑 |
| `requestWithInputs:inputIndices:...` | runtime_dump:1842 | ane_bridge.m:194 | 7-9개 파라미터 오버로드 |
| `_ANEServicesDeviceOpen` | ANEServices_c_functions:2 | 미사용 | ObjC 레벨에서 자동 처리 |
| `_ANEServicesProgramCreate` | ANEServices_c_functions:12 | 미사용 | ObjC 레벨에서 자동 처리 |
| `_ANECCompile` | ANECompiler_c_functions:4 | 미사용 | MIL 텍스트 경로에서 자동 처리 |

### 7.3 데이터 포맷별 비교

| 포맷 | 우리 발견 | maderix 구현 | 상세 |
|------|----------|-------------|------|
| MIL 텍스트 IR | `kANEFModelMILValue` 키만 발견 | 완전한 구문 구현 | program/func/operation 3단계 구조 |
| Weight Blob (FP16) | 미발견 | 128B 헤더 + fp16 | 매직넘버 0xEFBEADDE, 오프셋 64 |
| Weight Blob (INT8) | 미발견 | 64B 헤더 + int8 | 매직넘버 동일, bit_width 마커 |
| IOSurface 레이아웃 | `_ANEIOSurfaceObject` 클래스만 | [1,C,1,S] channel-first | fp16 direct I/O가 37% 더 빠름 |
| Weight Dictionary | 미발견 | `{@"@model_path/...": {offset, data}}` | 경로-기반 가중치 매핑 |
| 텐서 형상 규약 | 미발견 | 4D [batch, channels, height, spatial] | height=1 고정, ANE 하드웨어 제약 |

### 7.4 런타임 제약 비교

| 제약 사항 | 우리 발견 여부 | maderix 발견 내용 |
|-----------|--------------|------------------|
| QoS 값 21 | 미발견 | 모든 API 호출에서 21 사용 |
| ~119 컴파일 제한 | 미발견 | ANE 컴파일러 리소스 누수, exec() 우회 |
| 단일 입력 제약 | 미발견 | 다중 입력 시 0x1d 에러, 패킹으로 우회 |
| SDPA 마스킹 무시 | 미발견 | ANE가 attn_mask 무시, CPU 폴백 필요 |
| FP16 기울기 언더플로 | 미발견 | 전역 loss 스케일링(256*NLAYERS)으로 대응 |
| 로드 실패 재시도 | 미발견 | 100ms 후 1회 재시도 패턴 (ane_bridge.m:146) |

---

## 부록: 파일 참조 목록

### 우리 Stage 1-2 산출물
- `stage1/results/ane_candidates.txt` — ANE 프레임워크 후보 4개
- `stage1/results/ane_libs.txt` — ANE 라이브러리 경로 목록
- `stage1/results/ml_libs.txt` — ML 관련 라이브러리 50개
- `stage2/results/symbol_categories.txt` — 프레임워크별 심볼 분류 (488개+)
- `stage2/results/hardware_candidates.txt` — 하드웨어 접근 후보 21개
- `stage2/output/AppleNeuralEngine_objc_classes.txt` — ObjC 클래스 34개
- `stage2/output/ANEServices_c_functions.txt` — C 함수 46개
- `stage2/output/ANECompiler_c_functions.txt` — C 함수 138개
- `stage2/output/ANECompilerService_strings_config.txt` — 설정 키 44개
- `stage2/output/ANECompilerService_exports.txt` — 익스포트 심볼 80개
- `stage2/output/runtime_dump_output.txt` — ObjC 런타임 덤프 136개 클래스

### maderix/ANE 참조 구현
- `reference/maderix_ANE/api_exploration.m` — 초기 API 탐색
- `reference/maderix_ANE/inmem_basic.m` — 기본 in-memory 컴파일 PoC
- `reference/maderix_ANE/bridge/ane_bridge.h` — C API 래퍼 헤더
- `reference/maderix_ANE/bridge/ane_bridge.m` — 핵심 구현 (372줄)
- `reference/maderix_ANE/training/training_dynamic/mil_dynamic.h` — MIL 생성기
- `reference/maderix_ANE/training/training_dynamic/io.h` — IOSurface I/O
- `reference/maderix_ANE/training/training_dynamic/train.m` — 훈련 루프
- `reference/maderix_ANE/README.md` — 프로젝트 문서
