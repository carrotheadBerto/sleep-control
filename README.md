# Sleep Control

버전별 변경 사항은 [업데이트 일지](CHANGELOG.md)에 기록합니다.

`outputs/Sleep Control.app`을 열면 메뉴바 아이콘으로 현재 잠자기 설정을 확인할 수 있습니다. 달은 잠자기 허용, 빗금 친 달은 잠자기 금지를 뜻합니다. 메뉴에서 켜기/끄기, 설정, 종료를 선택할 수 있습니다. 켜기는 배터리와 전원 어댑터의 기존 화면 꺼짐 시간을 각각 보관하고 둘 다 0으로 설정하며 자동 잠자기도 끕니다. 끄기는 두 시간을 각자의 원래 값으로 복원하고 자동 잠자기를 허용합니다. 앱을 종료해도 이 설정은 유지됩니다. 첫 변경 또는 도우미 업데이트 때 macOS의 관리자 권한 확인 창이 한 번 나타날 수 있습니다. 이후에는 같은 Mac 사용자 계정에서 관리자 인증 없이 켜고 끌 수 있습니다. 앱은 암호를 저장하지 않습니다.

메뉴와 설정 창은 macOS에서 선택한 앱 언어에 따라 한국어 또는 영어로 표시됩니다. 메뉴바의 설정(⌘,)에서 시스템 기본값·한국어·English 중 하나를 선택할 수 있으며 즉시 적용됩니다. ⌘W는 설정 창만 닫고 메뉴바에서 다시 열 수 있습니다. ⌘Q는 앱을 종료합니다.

다시 빌드하려면 터미널에서 `./work/build.sh`를 실행하세요. 상태 판독 검사: `./outputs/Sleep\ Control.app/Contents/MacOS/SleepControl --self-test`. 도우미 명령 검사: `./outputs/Sleep\ Control.app/Contents/Resources/SleepControlHelper --self-test`.

상태는 `/usr/bin/pmset -g`에서 읽고, 도우미는 정해진 ON/OFF 명령에서만 `/usr/bin/pmset`으로 전원 설정을 변경합니다. 기존 화면 시간은 root 소유의 `/var/db/local.sleepcontrol/display-sleep.json`에 저장합니다. ON을 반복해도 원래 시간은 덮어쓰지 않습니다. 중간에 중단되어 백업은 있으나 자동 잠자기 금지가 꺼져 있으면 메뉴에 ‘복원 필요’와 ‘복원’을 표시합니다. 도우미는 설치한 계정의 연결만 받고 `HELLO2`, `STATUS2`, `ON`, `OFF` 요청만 허용합니다. 앱이 활성화되거나 5초가 지나면 표시를 갱신합니다.

도우미를 제거하기 전에 반드시 앱에서 **끄기** 또는 **복원**을 눌러 화면 시간을 복원하세요. 도우미를 먼저 제거하면 저장된 화면 시간을 앱에서 복원할 수 없습니다. 도우미 제거(관리자 인증 필요): `sudo launchctl bootout system/local.sleepcontrol.helper; sudo rm -f /Library/LaunchDaemons/local.sleepcontrol.helper.plist /Library/PrivilegedHelperTools/local.sleepcontrol.helper /var/run/local.sleepcontrol.sock`. 이 명령은 화면 시간 백업을 삭제하지 않으며 현재 전원 설정도 바꾸지 않습니다.
