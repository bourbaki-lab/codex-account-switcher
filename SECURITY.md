# Security

버전 1.0.2 build 22 기준입니다. 이 문서는 앱이 실제로 하는 일을 코드 기준으로 적습니다. 문서와 코드가 다르면 코드가 맞고, 문서의 오류는 버그로 알려 주세요.

## 보안 목표

Codex Account Switcher는 `~/.codex/auth.json`을 사용자가 고른 프로필의 인증으로 바꾸고, 로컬 프로젝트·사이드바 구성을 대상 계정에 전달합니다. 비밀번호·MFA 코드·브라우저 쿠키는 취급하지 않습니다. 로그인은 공식 Codex App Server의 브라우저 또는 device-code 흐름으로만 합니다.

## 저장 데이터

모두 `~/Library/Application Support/CodexAccountSwitcher/` 아래이며 폴더 `0700`, 파일 `0600`입니다.

| 데이터 | 위치 | 보호 |
|---|---|---|
| 프로필 메타데이터 | `profiles.json` | 이메일 마스킹 |
| 프로필 인증 | `Profiles/<UUID>.casprofile` | AES-GCM |
| 바꾸기 전 프로필 보존본 | `ProfileHistory/` | AES-GCM |
| 긴급복구 백업 | `Recovery/` | AES-GCM |
| 프로젝트 설정 복구본 | `ProjectStateBackups/<UUID>/` | 평문. 로컬 경로와 사이드바 설정 포함 |
| 대화별 계정 지정(실험) | `Routing/selection.json`, `Routing/requests.jsonl` | 평문. 대화 ID와 프로필 ID |
| 로컬 소켓(실험) | `Routing/vault.sock`, `Routing/vault.lock` | 아래 "로컬 인증 소켓" 참고 |
| 암호화 키 | macOS Keychain | `AfterFirstUnlockThisDeviceOnly` |
| 활성 인증 | `~/.codex/auth.json` | 원자 교체, `0600` |

AES-GCM 키는 256비트 보안 난수로 처음 한 번 만듭니다. 최초 Keychain 조회 후에는 앱 프로세스 메모리에서만 재사용하고 앱을 끝내면 사라집니다. Keychain 읽기·쓰기·삭제에 실패하면 작업을 중단하며 파일 기반 키나 평문 fallback은 없습니다.

고유 번호를 바꾸기 전에 만든 키가 있으면, 키가 처음 필요할 때 지금 이름으로 한 번 복사합니다. 예전 키는 이전 빌드로 돌아갈 수 있게 남겨 두고, `--purge-data`는 둘 다 지웁니다. 예전 키를 읽지 못하면 새 키를 만들지 않고 중단합니다.

## 로컬 인증 소켓 (실험 기능, 알려진 위험)

앱은 실행될 때 Unix 소켓 `Routing/vault.sock`을 엽니다. 대화마다 다른 계정을 쓰게 하려던 실험 기능의 일부로, 메뉴에서는 이 기능을 뺐지만 소켓은 여전히 열립니다. 이 저장소에는 소켓을 쓰는 프로그램이 들어 있지 않습니다.

- 소켓은 프로필 ID를 받으면 그 프로필의 **access token과 account ID를 평문으로 돌려줍니다.** 만료가 2분 넘게 남은 access token만 돌려주며 refresh token은 내보내지 않습니다.
- 접근 제한은 폴더 `0700`, 소켓 `0600`, 접속한 프로세스의 사용자 ID 확인(`getpeereid`)입니다. 네트워크로는 열리지 않습니다.
- 따라서 **같은 macOS 사용자로 실행되는 다른 프로그램은, 앱이 켜져 있는 동안 등록된 모든 계정의 access token을 요청할 수 있습니다.** 프로필 ID는 같은 폴더의 메타데이터에서 읽을 수 있습니다. 암호화 보관만 있을 때보다 보호 수준이 낮습니다. 지금 로그인된 계정 하나는 원래도 `~/.codex/auth.json`에 같은 수준으로 놓여 있지만, 이 소켓은 그 범위를 등록된 전체 계정으로 넓힙니다.
- 실행 파일에는 같은 일을 하는 명령행 모드(`--relay-command`, 표준 입력으로 JSON을 받아 표준 출력으로 응답)가 있습니다.
- 소켓을 끄는 설정은 아직 없습니다. 이 위험을 받아들일 수 없으면 앱을 쓰지 않거나, 쓸 때만 켜고 끝나면 종료하세요.

## 네트워크 요청

- 등록·로그인·프로필별 한도 조회: 공식 앱에 들어 있는 Codex 실행 파일의 App Server를 띄워 `account/*` 메서드로 처리합니다. 앱이 직접 OAuth 주소를 부르지 않습니다.
- 현재 `auth.json` 계정의 사용량: 앱이 그 파일의 access token으로 `https://chatgpt.com/backend-api/wham/usage`에 **직접** 읽기 전용 GET을 보냅니다. 캐시와 쿠키를 쓰지 않는 일회성 세션이고, 리다이렉트는 거부하며, 15초 제한이 있고, 응답의 계정 ID와 이메일을 확인합니다. 공식 문서에 없는 주소입니다. 메뉴가 열려 있는 동안 30초마다 반복됩니다.
- 그 밖의 서버로 보내는 요청, 원격 수집(telemetry), 자동 업데이트는 없습니다.
- Claude 탭과 한도 전략 탭은 네트워크 요청을 하지 않습니다.

## 다른 프로세스에 하는 일

- 프로세스 목록 읽기: `/bin/ps`와 `sysctl(KERN_PROCARGS2)`로 Codex CLI와 그 부모 프로세스의 실행 인자를 읽습니다. 환경 변수는 읽지 않습니다.
- Codex CLI 종료: 사용자가 종료 방법을 고른 뒤에만 `SIGINT` → `SIGTERM`. `CLI 강제 종료 후 전환`을 고른 경우에만, 승인 당시 확인한 프로세스(PID와 시작 시각 일치)에 `SIGKILL`.
- 작업 스크립트 일시정지: 사용자가 `작업 일시정지·CLI 종료 후 전환`을 고른 경우에만, CLI의 바로 위 부모인 Node/Python 스크립트에 `SIGSTOP`. 앱이 자신을 별도 세션의 감시 프로세스로 한 번 더 실행해(`--cli-producer-watchdog`) 전환 종료 또는 최대 240초 뒤 `SIGCONT`로 재개합니다. 이 감시 프로세스는 재개를 보장하려고 `SIGTERM`·`SIGINT`·`SIGHUP`을 무시합니다.
- 공식 앱: Bundle Identifier로 정상 종료와 재실행. 15초 안에 끝나지 않으면 별도 승인 후에만 강제 종료.
- Claude 앱: `가져오기`·`되돌리기`를 승인했을 때만 정상 종료와 재실행. 20초 안에 끝나지 않으면 아무것도 바꾸지 않습니다.

## 전환 안전장치

- 전역 `fcntl` lock과 프로세스 내부 registry로 동시 전환 방지
- 대상 계정의 인증·한도를 먼저 확인하고, 거부되면 현재 계정과 실행 중 작업을 그대로 둠
- 같은 계정이 두 프로필에 연결돼 있으면 전환·추천에서 제외
- 종료되지 않는 CLI가 있거나 승인 뒤 새 CLI가 뜨면 인증 변경 전 중단
- 교체 전 기존 인증을 암호화 백업
- 임시 파일 `0600` → write → `fsync` → atomic rename → 디렉터리 `fsync`
- JSON 구조, 최종 권한, `account/read`, 대상 이메일 검증
- 공식 앱이 멈춘 구간에 인증 외 보호 상태가 바뀌거나, 재실행 후 보호 파일이 삭제됐거나, 계정 검증에 실패하면 자동 롤백
- 프로젝트 설정은 허용된 로컬 사이드바 필드만 대상 계정 슬롯에 전달. 계정 식별자 불일치·알 수 없는 구조·동시 변경 시 중단. 실패 시 바꾼 필드만 되돌림
- 호스트 관리 인증에서는 private token을 읽지 않고 검증된 `auth.json`만 교체
- 프로필별 한도 조회는 무작위 `0700` 임시 `CODEX_HOME`에서 하고, 갱신된 인증을 다시 봉인한 뒤 평문을 best-effort로 제거
- 한도 조회와 계정 전환을 직렬화하고, 교체 직후 회전형 refresh token을 강제로 다시 갱신하지 않음

세션 보호 검사는 경로·크기·수정 시각을 봅니다. 같은 크기·같은 수정 시각으로 내용만 바뀐 경우까지 잡는 전체 해시 검사는 아닙니다.

## Claude 탭

읽는 파일: `~/Library/Application Support/Claude/`의 `config.json`, `claude-code-sessions/…/local_*.json`, `plan-usage-history.json`, 그리고 `~/.claude.json`의 계정 표시 정보(이메일은 마스킹해 `Claude/accounts.json`에 기억). 쓰는 파일: 현재 계정의 세션 목록 폴더에 복사하는 목록 파일뿐입니다. Claude 로그인 정보·토큰은 읽지도 바꾸지도 않으며 Anthropic 서버에 요청하지 않습니다.

## 로그

로그에는 단계, 성공·실패, 안전한 경로, 오류 코드, 앱/CLI 버전, 프로필 ID만 남깁니다. `access_token`, `refresh_token`, `id_token`, `authorization`, `bearer`, `sk-`, JWT 모양 문자열과 이메일은 저장 전에 가립니다. 인증 JSON 원문과 브라우저 로그인 URL은 남기지 않습니다.

## 하지 않는 일

- 공식 앱 수정·복제·재서명·패치·인젝션
- 비공개 프레임워크 또는 공식 앱의 비공개 Keychain 항목 접근
- 브라우저 쿠키·네트워크 트래픽 가로채기
- 비밀번호·MFA·세션 쿠키 저장
- 한도 도달 시 자동 계정 순환
- 세션 원문·프로젝트 파일·워크트리·권한 설정의 계정별 복제(로컬 사이드바 메타데이터 전달만 함)

## 자동화 권한

`Guided Switch`를 선택하면 macOS `System Events`로 공식 앱 메뉴의 `Log Out`/`로그아웃` 항목만 실행합니다. 화면 내용, 키 입력, 다른 앱의 UI는 읽지 않습니다. 처음 실행할 때 macOS가 자동화 권한을 물을 수 있고, 거부하면 로그아웃하지 않고 중단합니다. Accessibility와 화면 녹화 권한은 요구하지 않습니다.

## 삭제와 복구

`scripts/uninstall.sh --purge-data`는 이 앱의 Application Support 폴더와 전용 Keychain 키만 지웁니다. `~/.codex`는 지우지 않습니다. 긴급복구는 공식 앱을 종료한 상태에서 `scripts/emergency-restore.sh`로 실행합니다.

APFS와 SSD에서는 파일 덮어쓰기가 물리 소거를 보장하지 않습니다. 앱은 임시 평문 인증의 수명을 줄이고 best-effort로 덮어쓴 뒤 지우지만, 이를 포렌식 수준의 삭제라고 하지 않습니다.

## 취약점 알리기

GitHub 저장소의 Security 탭에서 비공개로 알리거나 이슈로 남겨 주세요. 토큰이나 `auth.json` 내용은 붙이지 마세요.
