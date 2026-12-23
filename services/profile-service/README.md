# netly-profile

Зона ответственности: регистрация, вход и выдача токена, роли, источники дохода и обязательные расходы; далее — онбординг.

Фреймворк: Vapor + Fluent + JWT. Порт по умолчанию: 8081. База: `netly_profile`.

## Запуск

Настройки читаются из тех же переменных, что у Budget Service: `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD`, `DB_SSLMODE`, `JWT_SECRET` (обязателен, не короче 32 байт; без него сервис не стартует), `PORT`, `SERVICE_VERSION` (имя релиза, по умолчанию `dev`), `LOG_LEVEL` (`trace`, `debug`, `info` по умолчанию, `notice`, `warning`, `error`, `critical`; другое значение останавливает запуск с сообщением). Значения секретов в репозитории нет: `DB_PASSWORD` и `JWT_SECRET` берутся из `.env` (см. `.env.example`). `App migrate` и `App make-admin` тоже читают `JWT_SECRET`, потому что настройка приложения общая.

```bash
../../scripts/stack.sh db-start        # PostgreSQL из .run/pgdata, обе базы созданы
set -a && . ../../.env && set +a
export DB_NAME=netly_profile PORT=8081
swift run App migrate --yes          # создать таблицу users
swift run App                        # сервер на :8081
swift run App make-admin a@netly.kz  # выдать роль admin существующему аккаунту
```

## Эндпоинты

| Метод | Путь                    | Доступ       | Описание                                          |
| ----- | ----------------------- | ------------ | ------------------------------------------------- |
| GET   | `/`                     | все          | Имя сервиса и `version`, без обращения к базе      |
| GET   | `/health`               | все          | Проверка с базой данных: `200` или `503`           |
| GET   | `/metrics`              | все          | Метрики Prometheus                                 |
| POST  | `/api/v1/auth/register` | все          | Регистрация, `201` и аккаунт с ролью `user`        |
| POST  | `/api/v1/auth/login`    | все          | Вход, `200` и JWT на 15 минут                      |
| GET   | `/api/v1/users/me`      | user, admin  | Аккаунт владельца токена                           |
| GET   | `/api/v1/admin/users`   | admin        | Все аккаунты постранично; `user` получает `403`    |
| GET, POST | `/api/v1/income-sources` | user, admin | Свои источники дохода: список постранично и создание (`201`) |
| GET, PATCH, DELETE | `/api/v1/income-sources/{id}` | user, admin | Один источник; чужой отвечает `404` |
| GET, PUT | `/api/v1/expenses` | user, admin | Обязательные расходы: `rent`, `food`, `utilities`, `transport`; `PUT` заменяет весь набор, пропущенное равно 0 |
| GET   | `/api/v1/users/me/baseline` | user, admin | Гарантированный и ожидаемый доход и обязательные расходы за месяц; его вызывает Budget Service |

Источник дохода: `name`, `payPeriod` (`hourly`, `daily`, `weekly`, `monthly`, `fixed`), `rate`, `unitsPerWeek` (часы или дни в неделю, только для `hourly` и `daily`, там обязателен), `isRegular` (по умолчанию `true`); в ответе есть месячный эквивалент `monthlyAmount`.

Контракт: [`docs/api/profile-service.openapi.yaml`](../../docs/api/profile-service.openapi.yaml). Ошибки — `{"error": {"code": …, "message": …, "details": […]}}`, как у Budget Service.

## Health, логи и метрики

- **`GET /health`** выполняет `SELECT 1` через пул соединений с жестким лимитом 2 секунды. База отвечает: `200 {"status":"ok","service":"netly-profile","checks":{"database":"up"}}`. База недоступна, возвращает ошибку или отвечает дольше лимита: `503 {"status":"degraded","service":"netly-profile","checks":{"database":"down"}}`. Причина пишется в лог предупреждением, в тело ответа не попадает. Код: [`Observability/Health.swift`](Sources/App/Observability/Health.swift).
- **Логи** идут в stdout по одному JSON-объекту в строке: `time` (UTC, миллисекунды), `level`, `service`, `message`, `requestId` для строк внутри запроса, остальные поля как строки. На каждый запрос пишется строка `request completed` с `method`, `path` (шаблон маршрута, `unmatched` для неизвестного), `status` и `durationMs`; статус 500 и выше пишется уровнем `error`. Обработчик: [`JSONLogHandler.swift`](Sources/App/Observability/JSONLogHandler.swift).
- **Id запроса.** Корректный `X-Request-ID` клиента (1–64 печатных ASCII-символа) сохраняется, иначе создается новый; он возвращается в заголовке `X-Request-ID` ответа, в том числе при ошибках, и попадает в каждую строку лога этого запроса.
- **`GET /metrics`** (формат Prometheus 0.0.4, без токена): `http_requests_total{method,route,status}`, гистограмма `http_request_duration_seconds` и `process_start_time_seconds`. Значения живут в памяти процесса и обнуляются при перезапуске.

## Пароли и токены

- Пароль 8 символов – 72 байта (bcrypt не учитывает байты после 72-го). Хранится только bcrypt-хеш с cost 12; хеширование выполняется в пуле потоков, чтобы не блокировать event loop.
- Неверный пароль и неизвестный email дают одинаковый `401 Invalid email or password`; для неизвестного email всё равно проверяется хеш, чтобы время ответа не выдавало, зарегистрирован ли адрес.
- Токен — JWT HS256 с `sub` (id пользователя), `role`, `iat`, `exp` = `iat` + 900 с. Budget Service проверяет его подпись общим `JWT_SECRET`.
- Поле `role` в теле регистрации игнорируется. Роль `admin` выдаёт только команда `App make-admin`.
- Вход и регистрация принимают не больше 10 запросов в минуту с одного IP-адреса на каждый маршрут; лишний запрос получает `429 too_many_requests` и заголовок `Retry-After`.

## Тесты

```bash
swift test
```

Проверки доступа, валидации, health и модульные тесты работают без базы (недоступную базу для `/health` имитирует подставленный пробник, а один тест идет в реальный пул на порт, где никто не слушает). Регистрация, вход и роли проверяются на PostgreSQL, если заданы `DB_*`, причем только в базе с суффиксом `_test`: тесты очищают таблицу `users` и не должны трогать рабочую `netly_profile`. Все тесты вместе с отчетом о покрытии запускает `scripts/test.sh profile` из корня репозитория.
