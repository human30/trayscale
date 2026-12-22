# Trayscale 3.2.0

[English](README.md) · **한국어**

오픈소스 `tailscale` CLI와 헤드리스 `tailscaled` 데몬을 위한 가벼운 macOS 네이티브 메뉴 바 앱입니다 (macOS 13+).  
`tailscaled`를 수정하지 않고도 메뉴 바에서 연결 관리, **File Drawer & Taildrop**, **Taildrive**, **Serve & Funnel**, **잠자기 방지(Prevent Sleep)**, 그리고 선택형 **Managed Exit Routing**까지 한 번에 다룰 수 있습니다.

![Trayscale 3.2.0 메뉴 바와 File Drawer 한눈에 보기](docs/images/hero-overview.png)

> Homebrew 등으로 설치한 오픈소스 헤드리스 `tailscaled`의 Unix 소켓에 직접 연결합니다. 공식 App Store / Standalone GUI 앱용이 아니며, Tailscale `v1.106.3` LocalAPI 및 CLI 규격 기준으로 검증되었습니다.

---

## 빠른 설치

먼저 오픈소스 `tailscale` 데몬이 실행 중이고, 현재 계정에 operator 권한이 부여되어 있어야 합니다.

```bash
brew install tailscale
sudo brew services start tailscale
sudo tailscale set --operator=$USER
```

그다음 Homebrew로 Trayscale을 설치하고 실행합니다.

```bash
brew tap human30/tap
brew install trayscale
brew services start trayscale
```

<details>
<summary><b>다른 설치 방법 (Universal DMG, 소스 빌드, 커스텀 경로, 구버전 마이그레이션)</b></summary>

### Universal DMG (GitHub Releases)
[GitHub Releases](https://github.com/human30/trayscale/releases)에서 `Trayscale-<version>-universal.dmg`(Apple Silicon + Intel)를 받아 **Applications** 폴더로 옮깁니다. ad-hoc 서명 앱이므로 Gatekeeper 경고가 뜨면 격리 속성을 한 번 해제해 주세요.

```bash
xattr -dr com.apple.quarantine /Applications/Trayscale.app
```

### 소스에서 직접 빌드 (`sudo`로 실행하지 마세요)
```bash
git clone https://github.com/human30/trayscale.git
cd trayscale
bash install.sh
```
CLI/소켓 경로를 직접 지정할 수도 있습니다(번들의 `Info.plist`에 저장되어 매 호출마다 `--socket=...`로 전달).
```bash
bash install.sh --tailscale /opt/homebrew/bin/tailscale --socket /var/run/tailscaled.socket
```
주요 옵션: `--login`(로그인 시 자동 실행), `--no-launch`, `--app-dir`, `--build-only`, `--local`, `--help`

### 자주 쓰는 Homebrew 명령
- 수동 실행: `trayscale` · 업데이트: `brew upgrade trayscale && brew services restart trayscale` · 중지: `brew services stop trayscale`

### 기존 `TailscaleTray`에서 이전
첫 실행 시 기존 `local.tailscaletray.app`의 Taildrop 자동 수신 여부와 다운로드 폴더 설정을 자동으로 가져옵니다. 같은 수신함을 동시에 읽지 않도록 기존 앱을 종료한 뒤 실행하세요.

</details>

---

## 메뉴 바 아이콘 한눈에 보기

![메뉴 바 아이콘 상태](docs/images/menubar-icons.png)

- **좌클릭**: 메뉴 열기 (열기 직전 최대 150ms만 기다려 최신 LocalAPI 상태를 반영하므로 버벅임이 없습니다).
- **우클릭** (또는 `Control`+클릭): **잠자기 방지(Prevent Sleep)** 즉시 토글 (켜지면 라이트/다크 모드 모두 잘 보이는 에메랄드 그린으로 변경).
- **아이콘 위로 드래그 앤 드롭**: 파일·폴더·웹 이미지를 **File Drawer**에 담고 바로 전송할 기기 메뉴를 띄웁니다.

---

## File Drawer & Taildrop

![File Drawer와 Taildrop 동작 흐름](docs/images/file-drawer-workflow.png)

### File Drawer 동작 방식 (3.2.0 신규)
- **드롭 즉시 안전 보관**: 메뉴 바 아이콘에 파일을 떨구면 메뉴가 열리기 *전에* 먼저 File Drawer에 저장됩니다. 메뉴를 실수로 닫거나 전송이 실패해도 선택한 파일이 날아가지 않습니다. **`⌥ Option`** 키를 누른 채 드롭하면 메뉴를 띄우지 않고 조용히 서랍에 모읍니다.
- **원본 파일은 절대 건드리지 않음**: 디스크에 이미 저장된 파일/폴더는 경로와 macOS 북마크로만 기억하므로(이름을 바꾸거나 옮겨도 추적), 원본이 이동·삭제되지 않습니다.
- **저장되지 않은 항목은 안전하게 사본 보관**: 브라우저에서 바로 끌어온 이미지, 앱의 약속 파일(`NSFilePromiseReceiver`), 임시 폴더의 파일은 `~/Library/Application Support/Trayscale/File Drawer/Copies/`에 사본을 뜹니다. 서랍을 비우면 휴지통으로 보내고, 드롭 직후 바로 전송에 성공하면 사본을 정리합니다.
- **폴더 자동 ZIP 압축**: Taildrop은 단일 파일 전송만 지원하므로, 폴더를 드롭하거나 서랍에서 보낼 때 macOS `ditto`로 임시 ZIP 압축 후 전송합니다.
- **Taildrop 없이도 임시 파일 서랍으로 활용**: 파일이 담겨 있으면 메뉴 맨 위에 **File Drawer**가 뜨고 아이콘 옆에 개수가 표시됩니다. 플로팅 창에서 **`Space`**(Quick Look 미리보기), **`Delete`**(제거), 개별 드래그 또는 상단 **`⠿ Drag all`**로 다른 앱에 복사 드래그할 수 있습니다.

### Taildrop 송수신 동작 방식
- **전송**: 동시에 최대 **3개**까지 전송 가능하며 메뉴의 **Active Transfers**에서 개별 취소할 수 있습니다. 전송 직전 기기 소유권을 다시 확인하고, IPv6 대상(`[IPv6]:`)과 `--` 인자 분리를 지원합니다.
- **자동 수신**: 기본 활성화(저장 위치 `~/Downloads`, 메뉴에서 변경 가능). CLI를 반복 폴링하는 대신 Unix 소켓 LocalAPI 롱폴(`/localapi/v0/files/?waitsec=25`) 하나로 대기하다 파일이 오면 `tailscale file get --conflict=rename`으로 덮어쓰기 없이 저장합니다. 잠자기 상태에서는 대기 요청을 자동으로 멈춥니다.

---

## Exit Node & Managed Exit Routing

![Exit Node와 Managed Exit Routing 메뉴](docs/images/exit-node-menu.png)

### Exit Node 제공 vs. 사용
- **이 Mac을 Exit Node로 제공 (`Advertise as Exit Node`)**: 오픈소스 macOS `tailscaled`가 기본 지원합니다. 토글을 켠 뒤 Tailscale 관리 콘솔에서 승인하면 됩니다(승인 전에는 **Pending Approval** 표시).
- **다른 기기를 Exit Node로 사용** *(실험적 기능)*: 오픈소스 macOS `tailscaled`는 클라이언트 Exit Node 라우팅을 공식 지원하지 않으며([#1650](https://github.com/tailscale/tailscale/issues/1650)), CLI로 해제할 때 macOS 기본 경로가 사라져 인터넷이 끊길 수 있습니다([#21395](https://github.com/tailscale/tailscale/issues/21395)). Trayscale은 `tailscaled` 바이너리를 건드리지 않고, 별도의 **선택형(opt-in) 라우팅 헬퍼**로 이 문제를 해결합니다.

### Managed Exit Routing 구현 방식

![Managed Exit Routing 아키텍처](docs/images/exit-node-architecture.png)

1. **최소 권한 분리**: `Trayscale.app`은 항상 일반 사용자로 실행됩니다. 별도 설치하는 루트 LaunchDaemon(`local.trayscale.routing`)은 `/var/run/trayscale-routing/control.sock`을 통해 딱 4가지 요청(`status`, `enable`, `disable`, `reconcile`)만 받으며, 셸 명령이나 경로·게이트웨이는 절대 전달받지 않습니다. 호출자 UID와 `tailscaled`의 root UID(0)도 `getpeereid()`로 직접 검증합니다.
2. **스플릿 라우트 우선순위 + Darwin 언더레이**:
   - 커널 라우팅 테이블을 `sysctl(NET_RT_DUMP2)`로 직접 읽고, IPN 버스·`SystemConfiguration`·`IOKit` 잠자기/깨우기·필터링된 `PF_ROUTE` 이벤트에 반응합니다.
   - 물리 인터페이스(`en0`)에 **인터페이스 스코프 기본 경로**를 두어 `tailscaled`의 Darwin 바인딩 소켓이 별도 IP 예외 목록 없이도 DERP/피어와 계속 통신하게 유지합니다.
   - `RTF_PROTO2` 마커가 붙은 **스플릿 기본 경로**(`0.0.0.0/1` + `128.0.0.0/1`, 유효한 물리 IPv6가 있으면 `::/1` + `8000::/1` 추가)를 현재 Tailscale `utunX`에 설치합니다. 더 구체적인 **로컬 LAN 경로**는 최장 접두사 일치(Longest-Prefix Match)에 의해 자동으로 보존됩니다.
3. **사전 점검(Preflight) & Fail-Open 복구**:
   - Exit Node 선택(수동 또는 **Automatic (Best Available)**) 전, 피어 신원 확인 → **3초 LocalAPI disco ping** → 헬퍼 최신 상태 확인을 통과해야만 설정을 반영합니다.
   - 헬퍼가 추가한 경로만 `fsync`된 `state.json` 저널에 기록합니다. Exit Node 해제(`None`) 시 복구 가능 상태를 먼저 확인하고, 해제·`tailscale down`·비활성화·비정상 종료 복구 시 최신 `SystemConfiguration` 기준으로 물리 기본 경로를 먼저 복원한 뒤 소유한 스플릿 경로만 정리합니다.
   - *참고*: 인터넷 단절 방지를 우선하는 fail-open 방식이므로 킬 스위치는 아닙니다. 실제 외부 IPv4/IPv6 변경 여부는 **Verify Egress IP…**로 바로 확인할 수 있습니다.

**라우팅 헬퍼 1회 설치** (다른 기기를 Exit Node로 쓸 때만 필요):

```bash
sudo /bin/bash "$(brew --prefix)/opt/trayscale/Trayscale.app/Contents/Resources/install_route_helper.sh" \
  --uid "$(id -u)" \
  --socket /var/run/tailscaled.socket
```

설치 후 메뉴에서 **Exit Node → Managed Exit Routing → Enable Managed Exit Routing**을 켜면 됩니다. 상세 동작, 제한 사항, 제거 방법은 [Managed Exit Routing 상세 문서(영문)](docs/managed-exit-routing.md)를 참고하세요.

---

## Taildrive & Serve / Funnel

![Taildrive와 Serve & Funnel 화면](docs/images/taildrive-and-serve.png)

- **Taildrive (공유 폴더)**
  - 다른 온라인 기기가 공유한 폴더(기기별 묶음, 메뉴를 열 때 최대 30초 간격으로 조회)와 이 Mac이 공유 중인 폴더를 한곳에 보여줍니다.
  - 폴더를 **클릭**하면 WebDAV 주소가 복사되고, 서브메뉴에서 macOS 내장 NetFS WebDAV(게스트 마운트)로 별도 앱·비밀번호·키체인 없이 바로 **Open in Finder / Mount / Eject**할 수 있습니다.
  - **Disconnect Tailscale** 시 마운트된 폴더가 있으면 Finder 멈춤을 막기 위해 먼저 추출(Eject)할지 물어봅니다.
- **Serve & Funnel**
  - `/localapi/v0/serve-config`에서 실시간 엔드포인트(외부 공개 **Funnel** / 내부 **Serve** / CLI 포그라운드 세션)를 조회하고, 브라우저 열기·URL 복사·개별 종료·전체 초기화를 지원합니다.
  - 네이티브 macOS 대화상자에서 포트·프로토콜(HTTPS/HTTP/TCP/TLS-Terminated TCP)·마운트 경로·파일/폴더 선택·PROXY 프로토콜까지 터미널 없이 설정합니다. Funnel 외부 공개 전에는 확인창을 띄우고, 테일넷 승인이 필요하면 승인 페이지 링크를 바로 열어줍니다.

---

## Devices, Prevent Sleep & Settings

![Devices, Prevent Sleep, Settings 메뉴](docs/images/devices-sleep-settings.png)

- **Devices**: 기기 행(또는 상단 `Connected · IP`)을 클릭하면 Tailscale IP가 바로 복사됩니다. 서브메뉴에서 OS, Direct/DERP 연결, Rx/Tx 트래픽, 실시간 LocalAPI **Ping**, **Open SSH in Terminal…**, **Taildrop 전송**, **Verify Egress IP…**(IPv4/IPv6 병렬 HTTPS 조회)를 실행할 수 있습니다.
- **Prevent Sleep**: 메뉴 행 클릭 또는 메뉴 바 아이콘 우클릭으로 켜고 끕니다. 마우스를 올리면 세부 옵션이 열립니다:
  - **Stay Awake With Lid Closed**: `pmset disablesleep` 사용(무비밀번호 `sudo -n` 우선 시도 후 macOS 관리자 인증, 앱 종료 시 해제 여부 확인).
  - **Keep Screen On (No Auto-Lock)**: 유휴 시 화면 꺼짐/자동 잠금 방지(IOKit 어설션).
  - **Turn Off Automatically**: 30분~8시간 프리셋 또는 최대 7일 커스텀 타이머.
- **Settings & Account**: `--accept-routes`, `--accept-dns`, **Shields Up**, **Tailscale SSH Server**, 서브넷 광고, App Connector, Peer Relay 포트/정적 엔드포인트, 호스트명, operator 계정, Web Client(`:5252`), 멀티 계정 전환/추가/별명/재인증/삭제까지 터미널 없이 제어합니다.
- **네이티브 Unix-socket LocalAPI**: `curl`이나 CLI 서브프로세스를 반복 실행하지 않고 Unix 소켓 HTTP/1.1과 `/localapi/v0/watch-ipn-bus?mask=22` 실시간 이벤트 스트림으로 동작해 유휴 리소스가 거의 들지 않습니다. 메뉴가 열린 상태에서 **`⌘R`**로 즉시 새로고침할 수 있습니다.

---

<details>
<summary><b>버전별 변경 요약 (3.2.0 → 2.5.2)</b></summary>

- **3.2.0**: **File Drawer** 추가(드롭 즉시 보관, 플로팅 창, Quick Look, 드래그 아웃 복사, 폴더 자동 ZIP, 웹 이미지/약속 파일 지원, 메뉴 바 개수 배지).
- **3.1.0**: **Taildrop**과 **Taildrive** 메뉴 분리; 원격 공유 폴더 목록 및 Finder 네이티브 WebDAV 마운트/추출; 연결 해제 시 안전 추출 안내.
- **3.0.0**: 메뉴를 10줄로 대폭 정리; **Prevent Sleep** 덮개/화면/타이머 옵션; **Automatic (Best Available)** Exit Node; Taildrive 공유·operator·릴레이·계정 삭제 추가.
- **2.8.0**: **Serve & Funnel** 메뉴 및 네이티브 설정 창; Tailscale 설정 대폭 확장; 메뉴 열기 전 150ms 빠른 갱신; Prevent Sleep 종료 확인창.
- **2.7.0**: 덮개 닫힘 **Prevent Sleep** 토글 및 메뉴 바 우클릭 단축키, 에메랄드 그린 아이콘.
- **2.6.0**: 네이티브 Unix-socket LocalAPI 전환(폴링 포크 제거), Exit Node 사전 점검 및 헬퍼 보안 강화(`fsync` 저널, `getpeereid` UID 0 검증, `PF_ROUTE` 필터링), 병렬 IPv4/IPv6 Egress 체크.
- **2.5.2 – 2.5.4**: 라이브 Exit Node 검증, 해제 시 경로 복구 가드, 듀얼 스택 IPv6 핸드오프, `⌘R` 새로고침.

*(라우팅 헬퍼 바이너리는 v2.7.0 이후 변경이 없으므로 2.7.0 이상에서 업데이트할 때 헬퍼를 다시 설치할 필요가 없습니다.)*

</details>

<details>
<summary><b>문제 해결 (Troubleshooting)</b></summary>

문제가 생기면 **Settings → Installation Info…**(오류 발생 시 상단 **Check Connection & Permissions…**)에서 진단 정보를 한 번에 복사해 확인할 수 있습니다.

| 증상 | 확인할 항목 |
|---|---|
| 소켓을 찾을 수 없음 | 헤드리스 `tailscaled`가 실행 중인지(`sudo brew services start tailscale`)와 소켓 경로 확인 |
| 수신 시 HTTP 403 오류 | `sudo tailscale set --operator=$USER`로 operator 권한 부여 (앱을 `sudo`로 실행 금지) |
| 라우팅 헬퍼 사용 불가 | **Exit Node → Managed Exit Routing → Routing Helper Setup…** 안내 명령을 1회 실행 |
| 헬퍼가 데몬 소켓 거부 | `/var/run/tailscaled.socket`처럼 root 소유의 신뢰 경로에 있는 소켓만 허용 |
| Exit Node 선택됐지만 경로 미적용 | **Routing Details…**에서 IPv4/IPv6 개별 상태, 경로 충돌, DNS 안내 확인 |

</details>

<details>
<summary><b>소스 구성, 테스트 & 참고 링크</b></summary>

| 파일 | 역할 |
|---|---|
| `Trayscale.swift` | AppKit 메뉴 바 UI, 메뉴 구성, Prevent Sleep, Taildrop/Taildrive/Serve 동작 |
| `TrayscaleCore.swift` | Unix-socket HTTP/1.1 LocalAPI 클라이언트, NDJSON IPN 스트림 디코더, 서브프로세스 실행기 |
| `FileDrawer.swift` | File Drawer 저장소, 북마크/사본 관리, 폴더 ZIP 생성, 플로팅 창 |
| `RoutePolicy.swift`, `TrayscaleRouteHelper.swift` | 순수 라우팅 계획·충돌/복구 정책 및 macOS 커널 RIB/SC/IOKit 어댑터 |
| `RouteHelperProtocol.swift`, `RouteHelperClient.swift` | 4개 명령 전용 IPC 프로토콜 및 클라이언트 |
| `install.sh`, `script/*.sh`, `tests/*` | 트랜잭션 설치기, 헬퍼 설치/제거 스크립트, DMG 빌더, 테스트 스위트 |

로컬 테스트 실행 (실제 `tailscaled` 데몬이나 시스템 라우팅을 건드리지 않습니다):
```bash
bash script/test.sh
```
로컬 빌드 검증: `bash script/build_and_run.sh --verify` · 로그 보기: `bash script/build_and_run.sh --logs`

**참고**: [Tailscale LocalClient](https://github.com/tailscale/tailscale/blob/v1.106.3/client/local/local.go) · [Taildrop LocalAPI](https://github.com/tailscale/tailscale/blob/v1.106.3/feature/taildrop/localapi.go) · [Taildrive](https://tailscale.com/kb/1369/taildrive) · [Managed Exit Routing Design](docs/managed-exit-routing.md)

</details>

## 라이선스

MIT License — 자세한 내용은 [LICENSE](LICENSE)를 참고하세요.
