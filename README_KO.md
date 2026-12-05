# TailscaleTray 2.0.0

macOS의 오픈소스 `tailscale` CLI와 `tailscaled`에 메뉴 막대 UI, Exit Node 선택, Taildrop 파일 전송·자동 수신을 추가하는 개인용 보조 앱입니다.

## 먼저 알아둘 범위

- macOS 13 이상, Swift 5.7 이상을 제공하는 Xcode Command Line Tools 또는 Xcode가 필요합니다.
- **이미 설치·실행 중인 오픈소스/headless `tailscaled`와 Unix 소켓을 사용합니다.** 공식 App Store/Standalone GUI 앱의 확장 기능으로 만든 프로그램은 아닙니다.
- 설치 스크립트는 기존 Tailscale 데몬을 설치하거나 재시작하지 않고, 소켓 권한이나 네트워크 설정을 변경하지 않습니다.
- Swift 소스, 설치 프로그램, 테스트를 함께 제공합니다. 현재 제공 환경은 Linux이므로 **실제 macOS 앱 빌드·서명·UI 동작은 아직 실행 검증하지 않았습니다.** 설치할 때 Mac에서 컴파일하며, 컴파일이나 서명 검증에 실패하면 기존 앱을 교체하지 않습니다.
- Tailscale 프로토콜은 공식 v1.106.3 소스와 대조했습니다. 모든 과거·향후 버전과의 호환성을 보증하지 않습니다.

## 빠른 설치

압축을 풀어 이 README와 `install.sh`, `TailscaleTray.swift`, `TailscaleCore.swift`가 같은 폴더에 있는지 확인한 뒤 실행합니다.

```bash
cd ~/Downloads/TailscaleTray
bash install.sh
```

압축을 다른 위치에 풀었다면 해당 폴더로 이동하세요. **sudo를 붙이지 않습니다.**

기본 설치 위치는 `~/Applications/TailscaleTray.app`입니다. 설치가 완료되면 앱을 열고, 메뉴 막대에 아이콘을 표시합니다. 알림 권한을 허용하면 전송·수신 결과를 시스템 알림으로 받을 수 있습니다. 알림을 허용하지 않아도 메뉴의 **최근 결과**에서 확인할 수 있습니다.

Command Line Tools가 없다는 오류가 나오면 Mac에서 다음 명령으로 설치한 후 다시 실행합니다.

```bash
xcode-select --install
```

### 경로를 직접 지정해야 하는 경우

```bash
bash install.sh \
  --tailscale /opt/homebrew/bin/tailscale \
  --socket /var/run/tailscaled.socket
```

자동 검색 CLI 경로는 `/opt/homebrew/bin/tailscale`, `/usr/local/bin/tailscale`입니다. 소켓은 `/var/run/tailscaled.socket`, `/opt/homebrew/var/run/tailscaled.socket`, `/usr/local/var/run/tailscaled.socket`을 차례대로 확인합니다. 앞의 소켓에 연결하지 못하면 다음 후보를 확인합니다. 지정된 경로에 공백이 있으면 따옴표로 감싸세요.

선택한 CLI 경로와 소켓 경로는 앱 번들에 기록합니다. 모든 CLI 명령에도 같은 `--socket=...`을 붙여, 상태 감시와 설정·전송이 다른 데몬으로 향하지 않게 합니다. Homebrew 업그레이드 후에도 일반적인 심볼릭 링크 경로를 유지할 수 있도록 셀러의 버전별 경로로 바꾸지 않습니다.

### 설치 옵션

| 명령 | 동작 |
|---|---|
| `bash install.sh` | 기본 폴더에 설치하고 실행. 기존 로그인 자동 실행 설정 유지 |
| `bash install.sh --no-launch` | 설치 후 앱 실행 생략 |
| `bash install.sh --login` | 설치·실행하고 다음 macOS 로그인부터 자동 실행 |
| `bash install.sh --no-login` | 이 앱의 로그인 자동 실행을 해제하고 설치·실행 |
| `bash install.sh --login --no-launch` | 지금 실행하지 않고, 다음 로그인부터 자동 실행 |
| `bash install.sh --app-dir "$HOME/Applications"` | 설치 폴더 지정 |
| `bash install.sh --build-only` | `dist/TailscaleTray.app`만 빌드. 데몬 연결 검사·실행·로그인 설정 변경 생략 |
| `bash install.sh --local` | 프로젝트 `dist`에 빌드·실행. 사용자 로그인 설정은 변경하지 않음 |
| `bash install.sh --help` | 전체 옵션 확인 |

`--build-only`라도 Mac의 Swift 도구와 macOS SDK는 필요합니다. 오프라인 빌드에서는 지정된 경로나 기본 경로를 기록하며, 실제 CLI나 소켓이 동작하는지 확인하지 않습니다. 해당 `dist` 앱이 실행 중이면 교체를 거부합니다.

로그인 자동 실행은 기본적으로 새로 켜지지 않습니다. `--login`은 사용자 LaunchAgent를 기록하고 다음 로그인부터 적용합니다. `--local`과 `--build-only`는 로그인 설정을 변경하지 않습니다.

## 업데이트와 백업

같은 폴더에서 `bash install.sh`를 다시 실행합니다. 순서는 다음과 같습니다.

1. 운영체제, 컴파일러, CLI, 소켓을 검사합니다.
2. 별도 임시 위치에서 새 앱을 컴파일하고 로컬 ad-hoc 서명·서명 검증을 수행합니다.
3. 대상 설치 경로와 번들 ID가 모두 일치하는 기존 앱에 정상 종료를 요청합니다.
4. 기존 앱을 `TailscaleTray.backup.<날짜와 시각>.<임의값>` 폴더에 보관하고 새 앱으로 교체합니다.
5. 필요한 경우 이 앱의 로그인 설정을 갱신한 뒤 앱을 실행합니다.

진행 중인 전송은 앱 종료 때 중단되므로 업데이트 전에 전송이 끝나기를 기다리세요. 기존 앱이 정상 종료되지 않으면 강제로 종료하지 않고 설치를 중단합니다. 새 앱 교체 중 오류가 발생하면 기존 앱·로그인 설정을 복원합니다. 최종 설치 후 앱 열기에만 실패한 경우에는 설치된 앱을 유지하고 Finder에서 열도록 안내합니다.

동일 이름의 다른 앱이나 다른 번들 ID를 자동으로 덮어쓰지 않습니다. 예전 설치 스크립트의 번들 ID가 이번 버전과 다르면 해당 오류를 확인하고 기존 앱을 별도로 정리해야 합니다. 기존 `install.sh`는 제공되지 않았으므로 예전 설치 위치와 식별자를 추정해 변경하지 않았습니다.

한 사용자 세션에서 같은 번들 ID의 앱을 하나만 실행합니다. `--local`로 개발용 앱을 실행할 때 이미 다른 위치의 TailscaleTray가 실행 중이면 먼저 기존 앱을 종료하세요.

## 사용법

### 파일 보내기

Finder나 바탕화면의 파일을 메뉴 막대 아이콘에 놓고 기기를 선택합니다. 메뉴의 **Taildrop 파일 보내기**에서도 파일을 선택할 수 있습니다.

- 온라인 기기를 먼저 표시합니다.
- 같은 사용자 소유 기기를 표시하고, `TaildropTarget`이 제공하는 전송 불가 사유를 반영합니다.
- 오프라인 표시는 참고 정보로 사용하며 CLI가 실제 도달 가능성을 확인하도록 합니다.
- 폴더는 제외하고 ZIP 압축을 안내합니다. 읽을 수 없는 파일, 심볼릭 링크, 일반 파일이 아닌 항목도 제외합니다.
- 파일과 폴더가 섞여 있으면 유효한 파일만 보냅니다. 제외된 항목 수를 팝업과 전송 시작 결과에 표시합니다.
- IPv6 대상 주소는 `[IPv6]:` 형식으로 전달합니다. 파일 경로는 셸 명령 문자열로 합치지 않고 개별 인자로 전달합니다.
- 전송 작업은 최대 3건까지 동시에 시작할 수 있습니다. **진행 중인 전송** 메뉴에서 각각 취소할 수 있습니다.

전송에 상태 조회용 짧은 타임아웃을 적용하지 않습니다. 여러 파일 전송이 도중에 실패하거나 취소돼도 앞서 완료된 파일은 상대 기기에 남을 수 있습니다.

### 파일 받기

원본 코드와 같이 자동 수신은 초기 기본값이 켜짐입니다. **Taildrop 자동 수신** 메뉴에서 끌 수 있고 선택은 저장됩니다.

- 기본 받는 폴더는 `~/Downloads`입니다.
- **받을 폴더 선택…**으로 경로를 바꿀 수 있습니다.
- 앱 시작 시 이미 대기 중인 파일도 확인합니다.
- 수신함이 비어 있으면 long poll로 기다리며 불필요한 반복 CLI 실행을 하지 않습니다.
- long poll은 최대 하나, 실제 수신 명령도 최대 하나만 실행합니다.
- 자동 수신을 끄면 새 대기·수신을 중단합니다. 이미 진행 중인 수신은 끝까지 진행합니다.
- **현재 수신 취소**는 진행 중 수신을 중단하고 자동 수신도 끕니다. 같은 파일이 즉시 다시 시작되지 않게 하기 위한 동작입니다.
- 수신 중 수동 확인을 여러 번 눌러도 완료 후 추가 확인은 한 번으로 합칩니다.
- 파일 이름 충돌은 공식 CLI의 `--conflict=rename`으로 처리합니다.
- 빈 수신함에서는 완료 알림을 띄우지 않습니다. 실제 이동 수가 1개 이상일 때만 파일 수신 완료를 알립니다.
- CLI 출력 형식이 바뀌어 건수를 확인하지 못하면 완료 건수를 추정하지 않고 폴더 확인을 안내합니다.

수신 도중 취소·오류가 발생하면 일부 파일이나 미완성 파일이 받는 폴더에 남을 수 있습니다. 앱은 사용자의 파일을 임의로 지우지 않습니다. 디스크 용량이나 폴더 권한 때문에 같은 파일 수신이 계속 실패하면 재시도 간격을 늘리고 같은 오류 알림의 반복을 억제합니다.

### 연결과 Exit Node

메뉴에서 연결·연결 해제, Exit Node 선택, 로컬 LAN 접근을 각각 제어합니다.

- 일반 재연결은 추가 플래그 없는 `tailscale up`을 사용해 기존 비기본 설정을 보존합니다. 대기 시간은 앱의 프로세스 실행기가 관리합니다.
- Exit Node를 바꿀 때 LAN 접근 옵션을 함께 덮어쓰지 않습니다.
- 로컬 LAN 접근은 별도의 체크 메뉴로 변경합니다. 현재 설정을 확인하지 못했거나 Exit Node가 없으면 해당 항목을 비활성화합니다.
- 로그인이 필요하면 **로그인 계속하기…** 메뉴로 HTTPS 로그인 페이지를 열 수 있습니다. 브라우저는 사용자 클릭으로 엽니다.
- 메뉴를 그리는 동안 CLI 종료를 기다리지 않고, 백그라운드에서 갱신한 캐시를 표시합니다.

## 오류 확인

메뉴의 **설치 정보… / 연결·권한 상태 확인…**에서 사용 중인 CLI, 소켓, 받는 폴더, 백엔드 상태, 최근 연결 오류를 볼 수 있습니다.

| 상황 | 확인할 내용 |
|---|---|
| 소켓을 찾지 못함 | headless `tailscaled`가 이미 실행 중인지, 소켓 경로가 맞는지 확인 |
| 상태는 보이지만 수신이 HTTP 403 | 현재 사용자의 daemon operator 권한 확인. `/files/`는 GET이어도 write 권한이 필요 |
| CLI에서 설정 변경 거부 | operator 권한과 daemon 정책 확인. 앱을 sudo로 실행하거나 소켓을 모든 사용자에게 열지 않음 |
| Downloads 저장 실패 | macOS의 해당 앱 폴더 접근 권한, 선택한 폴더 존재·쓰기 권한·여유 공간 확인 |
| 상대 기기 선택 불가 | Taildrop 활성화, 기기 소유자, 상대 플랫폼과 PeerAPI 지원 확인 |
| 알림이 없음 | macOS 알림 설정에서 TailscaleTray 확인. 메뉴의 최근 결과로도 확인 가능 |
| 새 앱이 바로 종료됨 | 다른 위치의 같은 앱이 이미 실행 중인지 확인 |

자동 수신 오류는 기능 상태로 표시하며 데몬이나 권한을 자동으로 수정하지 않습니다. 공식 GUI Tailscale 앱만 설치된 환경은 이 패키지의 대상이 아닙니다.

## 소스 구조와 검증

| 파일 | 역할 |
|---|---|
| `TailscaleTray.swift` | AppKit UI, 메뉴·드롭, 사용자 설정, 알림, 전송·수신 상태 관리 |
| `TailscaleCore.swift` | 모델, LocalAPI, 이벤트 스트림, 취소 가능한 프로세스 실행기 |
| `install.sh` | 환경 확인, 컴파일, 번들 생성, 서명, 백업·교체, 로그인 옵션 |
| `script/build_and_run.sh` | 개발용 빌드·실행 진입점. 실제 빌드는 install.sh에 위임 |
| `script/test.sh` | 로컬 회귀 테스트 실행 |
| `tests/CoreTests.swift` | JSON·스트림·출력 병행 읽기·타임아웃·취소·종료 테스트 |
| `tests/install_test.py` | 네이티브 명령을 모킹한 설치 흐름 테스트 |

개발용 앱 빌드·실행:

```bash
bash script/build_and_run.sh --verify
```

운영 이벤트 제목만 담은 로그 보기:

```bash
bash script/build_and_run.sh --logs
```

실제 데몬을 호출하지 않는 코어·설치 테스트:

```bash
bash script/test.sh
```

Swift 컴파일러 없는 환경에서 설치 흐름만 확인:

```bash
bash script/test.sh --portable
```

### 이 패키지를 제공하기 전에 확인한 것

- 셸 스크립트 문법 검사 통과.
- Linux에서 설치 흐름 모킹 테스트 13개 통과.
- 소스 정적 검토 및 Tailscale v1.106.3의 API·CLI 계약 대조.
- 수신 오류 backoff, 오래된 callback 무효화, 종료 시 자식 프로세스 정리 등 상태 흐름 교차 검토.

### Mac에서 남아 있는 실행 검증

- Swift 소스 전체 빌드와 코어 테스트 실제 실행.
- 메뉴 막대 일반 클릭·오른쪽 클릭·Cmd+드래그.
- Finder 드롭, 파일·폴더 혼합 드롭, 선택 팝업 취소.
- 빈 수신함, 앱 시작 전에 도착한 파일, 연속 수신, 저장 권한 실패 후 복구.
- sleep/wake, daemon 종료·재시작, 전송 도중 취소·앱 종료.
- 로컬 알림 권한, 다운로드 폴더 접근 권한, 실제 로그인 자동 실행.

테스트 스크립트의 성공과 실제 네이티브 UI 검증은 구분해야 합니다. macOS의 `codesign`, `launchd`, JXA, AppKit은 제공 환경에서 실제 실행하지 않았습니다.

## 구현 참고 자료

- [Tailscale LocalClient — prefs, WaitingFiles, AwaitWaitingFiles](https://github.com/tailscale/tailscale/blob/v1.106.3/client/local/local.go)
- [Taildrop LocalAPI의 대기 파일 조회·권한](https://github.com/tailscale/tailscale/blob/v1.106.3/feature/taildrop/localapi.go)
- [Taildrop CLI — 인자·IPv6 대상·수신 결과](https://github.com/tailscale/tailscale/blob/v1.106.3/cmd/tailscale/cli/file.go)
- [IPN 이벤트 구독 상수](https://pkg.go.dev/tailscale.com@v1.106.3/ipn)
- [Tailscale up의 설정 보존 경로](https://github.com/tailscale/tailscale/blob/v1.106.3/cmd/tailscale/cli/up.go)
- [Apple NSRunningApplication](https://developer.apple.com/documentation/appkit/nsrunningapplication)

작성: 2026-12-04 · 버전 2.0.0
