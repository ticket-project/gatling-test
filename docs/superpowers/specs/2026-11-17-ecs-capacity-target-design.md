# ECS 운영 Core 수용량 측정 준비 설계 (2026-11-17)

## 요약

`run-step.ps1 -Prod`는 옛 운영 서버 한 대에 SSH로 들어가 `ticket-be` 컨테이너에서 비밀값·DB·지표를 읽는다. ECS로 옮긴 Core는
비공개 서브넷의 태스크라 들어갈 서버가 없다. 그래서 `-Ecs` 모드를 더해 **이 PC가 AWS API로 태스크·비밀값을 읽고, Core 지표와
DB는 SSM 포트 포워딩(misc 서버 중계)으로 이 PC 포트에 끌어온다.** 옛 EC2 경로(`-Prod`)는 그대로 둔다. 판정·수집 규칙과 결과
형식은 바꾸지 않는다.

ECS 전환과 측정 순서는 ticket 저장소 `docs/plans/scale-out-decisions.md`의 E절과 D3-3, D4-2가 원본이다.

## 지금 `-Prod`가 운영 서버에서 하는 일

| 하는 일 | 지금(옛 EC2) | ECS에서 막히는 이유 |
| --- | --- | --- |
| commit·Core IP | `docker inspect ticket-be` | SSH로 들어갈 Core 서버가 없다 |
| 부하 토큰용 JWT 비밀값 | `docker exec ticket-be printenv JWT_SECRET` | 같은 이유 |
| DB 조회(다음 회차, 회원 ID, DB 규모, 실행 전후 주문 ID, 중복 판매) | `ticket-be` 환경 변수의 DB 비밀번호로 psql 컨테이너 | 같은 이유 |
| Core 지표 1초 수집·회복 대기·긴 실행 자동 중단 | SSH 터널 → `ticket-be:8080` | ALB는 `/api/*`·`/ws`만 Core로 보내 `/actuator`는 밖에서 닿지 않는다 |
| 서버 조건 기록(`-CheckOnly`) | nginx·compose·`docker stats`·`free -m` | nginx·compose가 없다 |

판정은 Gatling 쪽 요청별 응답과 중복 판매로 한다(ticket `docs/core-capacity.md` "판정 기준", 2026-10-17). Core 지표는 회복 대기,
긴 실행 자동 중단, 원인 기록에 쓴다. 중복 판매 검사는 DB 조회라 DB 통로가 없으면 03-3은 INVALID다.

## 확인한 사실 (2026-11-17, AWS 읽기)

- 이 PC에 AWS CLI 2.36과 `session-manager-plugin`이 있다. psql은 없다.
- ECS 서버 역할 `ticket-ecs-instance-role`에 `AmazonSSMManagedInstanceCore`가 붙어 있다.
- Core 태스크 보안 그룹은 ECS 서버 보안 그룹의 8080을 받는다(Datadog 수집용). RDS 보안 그룹은 옛 Core 서버와 Core 태스크만 받는다.
- JWT 비밀값은 SecureString `/ticket/prod/shared/JWT_SECRET`이다. DB 주소는 태스크 정의 1번에서는 일반 환경 변수 `SPRING_DATASOURCE_URL`이었고, 2번부터는 공개 저장소에 남지 않게 SecureString `/ticket/prod/core/SPRING_DATASOURCE_URL`이다(2026-11-17 같은 날 바뀜).
- Core 태스크 정의(`ticket-be`)는 CPU 1792, 메모리 2560이고 이미지 태그가 commit이다.
- 운영 DB에는 `datadog` 계정(`pg_monitor`)이 있다. Datadog 수집용이다.

## 결정 (2026-11-17, 사용자)

| # | 정한 것 | 결정 | 고르지 않은 안 |
| --- | --- | --- | --- |
| 1 | 옛 EC2 경로 | 남기고 `-Ecs`를 더한다. ECS 전환 전에 Core를 고쳐 옛 EC2에서 다시 잴 수 있다 | ECS로 바꾸기(옛 EC2 재측정 때 이력에서 되살려야 함) |
| 2 | Core 지표 통로 | SSM 포트 포워딩, misc 서버 중계 | 부하 발생기 SSH 터널(코드는 가장 적지만 부하 발생기 없이 점검 못 함, 접속 기록 없음) |
| 3 | DB 조회 통로 | 2와 같은 SSM 포트 포워딩 + 이 PC의 psql | 부하 발생기 psql, 조회마다 일회성 ECS 태스크(수십 초씩 느림) |
| 4 | 비밀값 | 이 PC가 Parameter Store에서 받아 메모리에만. DB는 읽기 전용 측정 계정 | 사람이 환경 변수로 넣기, 앱 DB 계정(모든 권한) 쓰기 |
| 5 | 서버 조건 기록 | 아래 "서버 조건" 목록 | `docker stats`·`free -m`(한 순간 값, Datadog에 있음), ALB 설정(Terraform 코드에 있음) |

처음 추천은 2·3이 부하 발생기 경유였다. 사용자는 코드가 늘어도 부하 발생기 없이 점검하고, 접속을 IAM 권한·CloudTrail로 관리하는
AWS 권장 방식을 익히는 쪽을 골랐다.

## 설계

### 찾기 (이 PC, AWS API)

- Core 태스크: 클러스터 `ticket`, 서비스 `ticket-be`의 RUNNING 태스크(`list-tasks` → `describe-tasks`). 태스크마다 IP, 태스크 정의,
  올라간 서버.
- 중계 서버: Auto Scaling 그룹 `ticket-misc-asg`의 InService 인스턴스. measure 서버로 중계하면 SSM 에이전트가 Core와 CPU를
  나눠 써 측정이 흔들린다.
- DB 주소·이름: 태스크 정의의 `SPRING_DATASOURCE_URL`(일반 환경 변수, 없으면 `secrets`가 가리키는 SSM 값)을 지금 bash와 같은 방식으로 나눈다.

### 통로 (SSM 포트 포워딩)

문서 `AWS-StartPortForwardingSessionToRemoteHost`로 `aws ssm start-session`을 백그라운드 프로세스로 띄우고, 빈 로컬 포트가 TCP로
응답할 때까지(최대 30초) 기다린다.

- Core 지표: 태스크마다 세션 하나를 실행 내내 연다. `$MetricsUrls`가 그 로컬 주소들이 된다(여러 대 수집은 이미 된다).
- DB: 조회할 때마다 세션을 열고 닫는다. Session Manager는 기본 20분 동안 데이터가 없으면 세션을 닫는데, 03-3은 실행 직전과
  직후에만 조회해 15분·확정 실행 사이에 닫히기 때문이다.
- 실행이 끝나거나 중단되면 모든 세션 프로세스를 끈다(`Stop-ProdTunnel`이 여러 개를 닫게 한다).
- 에이전트는 NAT를 거쳐 SSM에 붙으므로 `terraform apply -var on=true`일 때만 된다.

### 통로 끊김과 Core 무너짐 구분

지금 1초 수집은 지표를 30초 연달아 못 읽어도 "Core가 무너졌다"로 보고 실행을 멈추고 FAIL로 남긴다. 통로만 끊겨도 FAIL이 된다.
수집 작업에 통로 프로세스 ID를 넘겨, 못 읽는 동안 통로 프로세스가 죽어 있으면 이유를 "metrics tunnel closed"로 남기고 판정을
INVALID로 한다. 실행은 그대로 멈춘다. 지표 없이 긴 실행을 계속하면 자동 중단 안전장치가 없기 때문이다. 옛 SSH 터널에도 같이 적용한다.

### 비밀값

- JWT: `aws ssm get-parameter --with-decryption`으로 `/ticket/prod/shared/JWT_SECRET`을 받아 토큰 생성에만 쓴다(지금처럼 메모리).
- DB: 측정 계정 비밀번호를 SecureString `/ticket/prod/loadtest/DB_PASSWORD`(가칭)에서 받아, psql 프로세스에만 `PGPASSWORD` 환경
  변수로 넘기고 바로 지운다. 명령행·파일·화면에는 남기지 않는다.
- 측정 계정 `loadtest_ro`(가칭): `members`·`orders`·`order_seats`·`performances`·`booking_performance_sales_policies`(판매 중 회차 고르기, P-034) SELECT만. DB 규모 통계(`pg_class.reltuples`)와
  `current_setting('max_connections')`는 기본 권한으로 읽힌다. 운영 DB 쓰기라 사용자가 만든다(SQL 초안은 Claude).

### 서버 조건 (`-CheckOnly`의 `server-conditions.txt`)

- Core 태스크 수, 태스크별 IP, 태스크 정의 revision과 이미지
- 태스크 CPU·메모리, 일반 환경 변수 중 `JAVA_TOOL_OPTIONS`와 이름에 `HIKARI`·`TOMCAT`이 든 것(secrets는 이름도 남기지 않는다)
- 태스크가 뜬 서버의 인스턴스 유형
- DB 규모, `max_connections`, 대형 회차 수(지금과 같은 SQL, 측정 계정)

## 바뀌는 곳

| 저장소 | 파일 | 바뀌는 것 |
| --- | --- | --- |
| ticket | `ops/terraform/security.tf` | RDS 보안 그룹에 ECS 서버 보안 그룹 5432 규칙(`rds_from_ecs_host`). 무료라 `on`과 상관없이 둔다 |
| gatling-test | `scripts/capacity/prod-target.ps1` | ECS 함수: 태스크·중계 서버 찾기, SSM 세션 열기·닫기, JWT·DB 비밀번호 받기, 이 PC psql 조회, 서버 조건 |
| gatling-test | `scripts/capacity/run-step.ps1` | `-Ecs` 스위치(`-Prod`를 켠다). ECS면 위 함수를 쓰고 `-CheckOnly`에 `-LoadHost`를 요구하지 않는다. `Invoke-BookingSql`의 ECS 분기, 통로 끊김 INVALID |
| ticket | `.agents/skills/core-capacity/production.md` | ECS 준비 순서와 `-Ecs` 실행 명령 |
| ticket | `ops/terraform/README.md` | 측정할 때 SSM 중계와 RDS 규칙 한 줄 |
| gatling-test | `scripts/capacity/README.md` | `-Ecs`가 하는 일과 통로 끊김 INVALID |

명령은 `-Prod -Ecs`로 쓴다. `-Ecs`만으로도 `-Prod`가 켜지지만, ticket `.claude/settings.json`의 허용 규칙이 `run-step.ps1 -Prod`로 시작한다.

## 처음 한 번 사람이 할 일

1. 이 PC에 PostgreSQL 클라이언트(psql) 설치. Docker psql은 Windows `127.0.0.1`에 연 포트에 닿지 않을 수 있어 쓰지 않는다(미확인).
2. 환경을 켠 날 운영 DB에 `loadtest_ro`를 만들고 비밀번호를 Parameter Store에 넣는다.

## 측정 절차에서 달라지는 것

1. `terraform apply -var on=true`, Cloudflare DNS를 ALB로(ticket `docs/plans/ecs-manual-setup.md` I). Gatling은 지금처럼
   `https://oneticket.site`로 요청한다. 인증서가 이 이름이라 ALB 주소로 직접 보내지 않는다.
2. `run-step.ps1 -Ecs -CheckOnly`(부하 발생기 없이 된다).
3. 부하 발생기를 켜고 `run-step.ps1 -Ecs -LoadHost ubuntu@<IP>`로 예열 → 사다리. 나머지는 지금 운영 측정과 같다.
4. 끝나면 `terraform apply -var on=false`, DNS 되돌리기, 부하 발생기 끄기.

## 이번에 하지 않는 것

- Datadog 모니터의 `host:ticket-core-prod` 범위(ECS 서버에는 들어오지 않는다). `ops/datadog` 정리는 별건이다.
- Queue를 켠 확인(core-capacity 9단계). `QUEUE_TOKEN_SECRET`이 SSM에 들어간 뒤 한다.
- 부하 발생기 여러 대(`-LoadHost` 하나만 받는다). 2대 측정에서 발생기 CPU가 모자랄 때 고친다(D3-3).

## 위험과 미확인

- ECS 최적화 AL2023 이미지에 SSM 에이전트가 있는지(2026-11-17 등록된 서버 0대라 못 봄). 없으면 시작 템플릿 user data에 설치를 더한다.
- AWS를 한 번 더 거치는 지연이 1초 수집에 주는 영향, DB 세션을 여닫는 데 걸리는 시간.
- 자동 모드의 권한 확인 장치가 운영 비밀값 읽기나 SSM 세션을 막을 수 있다(2026-10-17 운영 호스트 SSH를 막았다). 막히면 그 세션만
  매번 확인 모드로 돌린다.

## 검증

- 끈 상태: PowerShell 구문 검사, `-Prod`(옛 EC2) 인자 해석이 그대로인지, 조건·URL 나누기 같은 순수 함수.
- 켠 날: SSM 에이전트 등록 확인 → `-Ecs -CheckOnly` → 예열(5 users/sec) 한 번. 통로 끊김은 예열 중 세션 프로세스 하나를 꺼서
  INVALID로 끝나는지 본다.
- 예상 시간: Terraform 규칙 10분, 코드 3~4시간, 문서 30분, 켜서 확인 1시간(요금이 나가는 시간).
