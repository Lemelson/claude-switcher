# Claude Switcher

Полное описание проекта (переключатель, сборщик расходов и страницы в CodexBar) на английском: [README.md](README.md). Меню живёт в форке [Lemelson/CodexBar](https://github.com/Lemelson/CodexBar).

Переключатель аккаунтов **Claude** (приложение для Mac + Claude Code CLI / T3 Code), **Codex** и **Antigravity (Gemini)** в строке меню macOS.

## Как пользоваться

- Значок с двумя человечками в строке меню → щёлкнуть по аккаунту. Claude и T3 Code (если занят — сначала спросит) закроются, сохранённые данные входа подменятся с проверкой целостности, и приложения откроются уже в выбранном аккаунте.
- **Защита от смешивания токенов.** Перед сохранением, восстановлением и переключением проверяется совпадение `accountUuid` и `organizationUuid` между `~/.claude.json` и OAuth-токеном в Keychain (плюс проверка после записи), `lastKnownAccountUuid` в Desktop-профиле, `tokens.account_id` / `id_token` / `access_token` в Codex и email/JWT в Antigravity. Отравленный или чужой токен никогда не записывается поверх профиля.
- **Войти в новый аккаунт** → выберите сервис: **Claude**, **Codex** или **Antigravity**.
  - **Codex** и **Antigravity**: вход идёт в браузере через их собственные `codex login` / `agy login`, во временном месте. Текущий аккаунт при этом не выходит. Новый появится в меню, и переключатель спросит, перейти ли на него сразу. Пока браузер открыт, вместо этого пункта видно «Отменить вход».
  - **Claude** (или **Claude через ClaudeVPN**): Claude откроется на экране входа. Войдите, и примерно через 45 секунд переключатель сам спросит, как назвать новый аккаунт.
- **Не нажимайте «Выйти» (Log out) в самом Claude.** Выход отменяет вход на сервере, и сохранённая копия этого аккаунта перестаёт работать. Если это случилось, переключатель заметит выход по журналу Claude, пометит аккаунт «нужно войти заново» и сохранит вход сам, когда вы снова войдёте.
- **Открыть журнал** → `~/Library/Logs/ClaudeSwitcher/switcher.log`: каждое переключение, сохранение и восстановление (размеры файлов, UUID, без токенов), плюс строки о входе и выходе из журнала Claude (`~/Library/Logs/Claude/main.log`).
- **Спрашивать аккаунт при запуске Claude** (включено): если открыть Claude обычным способом и сохранено два аккаунта или больше, всплывёт окно выбора. Нажатие Enter оставляет текущий аккаунт.
- **Управление** → войти/обновить вход в CLI / T3 Code, переименовать или удалить аккаунт, а также **Подключать ClaudeVPN** для аккаунта (в меню у него пометка «· VPN»).
- **ClaudeVPN (split-tunnel).** Для VPN-аккаунтов переключатель управляет системным split-tunnel стеком (`xray-core` + `sing-box`, `/usr/local/libexec/claude-vpn/ctl`): через VPN идут только процессы и домены Claude/Anthropic, а остальной трафик Mac идёт напрямую. Перед входом в CLI (`claude auth login`) состояние VPN проверяется дважды — в приложении и внутри скрипта Терминала (`ensure-vpn`), а `cli-save --account-id --clear-on-mismatch` не позволяет сохранить случайно выбранный в браузере чужой аккаунт.
- **Аккаунты Codex** (второй раздел меню, виден, если на Mac есть хоть один аккаунт Codex): аккаунт из `~/.codex/auth.json` (с галочкой) и аккаунты, которые хранит CodexBar. Щелчок делает выбранный аккаунт активным через `CodexBarCLI codex-accounts promote`, сверяет целостность `account_id`, `id_token` и `access_token` и перезапускает T3 Code.
- **Аккаунты Antigravity (Gemini)** (третий раздел меню): добавление по Google OAuth refresh token (`Войти в новый аккаунт → Antigravity по токену…`) или через вход в браузере, хранение каждого аккаунта в отдельном слоте Keychain с проверкой email и токенов, автоматическое обновление access token и переключение с перезапуском Antigravity / T3 Code.

Без перезапуска Claude / T3 Code сменить аккаунт нельзя: они держат вход в памяти. Поэтому перезапуск делается автоматически.

## Как устроено

Вход Desktop хранится в `~/Library/Application Support/Claude`:
`Cookies`, `Local Storage`, `Session Storage`, `IndexedDB` и ключи `oauth:*`, `lastKnownAccountUuid`, `bootSideSessions`, `sshTransportFlagLastAnswer` в `config.json`.
Для каждого аккаунта копия этих файлов лежит в `~/Library/Application Support/ClaudeSwitcher/profiles/<id>/`, а CLI OAuth-токен (`claudeAiOauth`) и токены Antigravity — в отдельных записях macOS Keychain (`ClaudeSwitcher-cli-<id>`, `ClaudeSwitcher-antigravity-<id>`). В живом `Claude Code-credentials` подменяется только `claudeAiOauth`, а `mcpOAuth` и общие настройки `~/.claude.json` не трогаются.

Перед первым переключением делается резервная копия: `~/Library/Application Support/ClaudeSwitcher/backups/original-*` и `cli-original-*`.

## Сборка и проверки

```bash
./build.sh --install
```

Команда ставит приложение в `~/Applications/Claude Switcher.app`. В командной строке доступны:
- `ClaudeSwitcher list | cli-status | cli-save | cli-login <имя> | ensure-vpn --account-id <id> | add-current <имя> | restore <имя>`
- `ClaudeSwitcher antigravity-list | antigravity-save-current | antigravity-add-token`
- `ClaudeSwitcher codex-list [--json]`
- Изолированные самопроверки (не трогают реальный Keychain, профили и приложения): `ClaudeSwitcher cli-selftest`, `antigravity-selftest`, `codex-selftest`
- Полный тест с реальным `ClaudeVPN`: `ClaudeSwitcher selftest`
