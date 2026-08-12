# IKEA STARKVIND Edge Driver (PM2.5 지원)

STARKVIND 공기청정기의 팬 제어 + **PM2.5 / 공기질 등급 / 필터 상태**를 지원하는
SmartThings Edge 드라이버.

## 지원 기능
- `switch` : on = auto 모드, off = 정지
- `fanSpeed` : 수동 1~9단 (기기 raw 값 10~50, raw = 단수×5+5. IKEA 앱의 1~5단(0.5 간격) = 여기의 1~9단)
- `fineDustSensor` : PM2.5 (µg/m³)
- `fineDustHealthConcern` : PM2.5 기반 공기질 등급 (EU AQI 유사 구간)
- `filterStatus` : filterRunTime ≥ filterLifeTime(기본 259200분 = 6개월)이면 replace
- 설정(프리퍼런스) : 차일드락, 패널 LED 끄기

## 프로토콜 메모
- 제조사 전용 클러스터 `0xFC7D`, mfg code `0x117C` (IKEA of Sweden), endpoint 1
- 이 클러스터의 read / write / configure reporting은 **모두 ZCL 헤더에 mfg code가
  있어야** 동작. 없으면 `UNSUPPORTED_ATTRIBUTE` 응답
- PM2.5(attr `0x0004`, Uint16)는 `0xFFFF`이면 "측정 불가"(팬 정지/워밍업) — 값으로 emit하지 않음
- 리포팅 설정이 유실될 경우를 대비해 5분 주기 폴링 fallback 포함

## 배포
```bash
# SmartThings CLI 필요 (https://github.com/SmartThingsCommunity/smartthings-cli)
cd ikea-starkvind-pm25
smartthings edge:drivers:package .
smartthings edge:channels:create            # 채널이 없다면
smartthings edge:channels:assign            # 드라이버를 채널에 할당
smartthings edge:channels:enroll            # 허브를 채널에 등록
smartthings edge:drivers:install            # 허브에 설치
```

기존에 Mark 드라이버로 붙어 있던 기기는 앱에서
**기기 → 메뉴 → 드라이버 → 다른 드라이버 선택**으로 전환하면 됨.
전환 시 `driverSwitched` 라이프사이클에서 바인딩 + 리포팅 설정을 다시 걸도록 해뒀음.
(안 될 경우 기기 삭제 후 재페어링이 가장 확실)

## 디버깅
```bash
smartthings edge:drivers:logcat --hub-address=<허브 IP>
```
`Rx`/`Tx` 로그에서 cluster 0xFC7D 프레임과 mfg code 0x117C가 실리는지 확인.
