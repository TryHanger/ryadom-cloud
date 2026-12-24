# Сервер

Go + PostgreSQL в Docker. Работает на этом компьютере, снаружи недоступен.

## Запуск
Нужен запущенный Docker Desktop. Все команды из папки `server`.

    docker compose up -d --build --wait     # запустить
    docker compose logs -f server           # журнал, здесь же тестовые коды SMS
    docker compose down                     # остановить, данные сохраняются

Прототип на этом сервере: http://127.0.0.1:8080/app/ . Одна вкладка — один человек. Вход и оплата в нём ненастоящие, это работает только при `DEV_MODE=1`.

Проверка: http://127.0.0.1:8080/v1/config

`.env` уже создан со случайными паролями. На новом компьютере скопируйте `.env.example` в `.env` и заполните `DB_PASSWORD`, `CODE_SECRET` (не короче 32 символов) и `ADMIN_PASSWORD`.

## Админка
http://127.0.0.1:8080/admin/ : цены, таймер, тексты, правила показа, лимиты, A/B-тест, воронка. Пароль — строка `ADMIN_PASSWORD` в `.env` (от 16 знаков, без него админки нет). Начальные значения в `remote.json`, после первого сохранения живут в таблице `config_versions`, старые версии можно вернуть.

## Настройки продукта
`settings.json`: срок приглашения и когда точка считается старой. Лимиты друзей и тарифы берутся из админки. После правки: `docker compose restart server`.

## Дороги
Линия пути друга по улицам. Считает своя карта в контейнере `roads` (Valhalla, данные OpenStreetMap): в интернет она не ходит, снаружи недоступна, её журнал выключен. Без неё всё работает, путь рисуется прямыми от точки к точке.

Подготовить карту (один раз, для Казахстана около 5 минут и 1 ГБ). Скачать файл страны с https://download.geofabrik.de в отдельную папку, сверить с `.md5` и собрать:

    docker volume create ryadom-roads
    docker run --rm -v ryadom-roads:/custom_files -v <папка>:/in:ro --user root --entrypoint cp ghcr.io/valhalla/valhalla-scripted:3.9.3 /in/kazakhstan.osm.pbf /custom_files/
    docker run --rm -e serve_tiles=False -v ryadom-roads:/custom_files ghcr.io/valhalla/valhalla-scripted:3.9.3

Включить: в `.env` строки `COMPOSE_PROFILES=roads` и `ROADS_URL=http://roads:8002`, затем обычный запуск. Выключить: убрать обе. Пороги доверия к дороге в начале `roads.go`.

Прогоны: `TestWalks` ведёт выдуманного человека по известным маршрутам и измеряет линию, страница `walks/index.html` показывает его на карте. Как запустить, написано в `walks_test.go`.

## Тесты
    powershell -File test.ps1

Работают на настоящем PostgreSQL во временной базе, которая потом удаляется.

## Перед запуском для людей
`DEV_MODE=0`, HTTPS перед сервером, SMS-провайдер, ключи Apple и Google, резервные копии базы.
