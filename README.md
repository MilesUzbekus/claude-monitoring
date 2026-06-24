# claude-monitoring — мониторинг использования Claude у сотрудников

Лёгкая телеметрия использования Claude Code на рабочих местах: сбор → метрики → дашборд.

## Возможности
- Локальный сборщик читает JSONL-сессии и шлёт метрики.
- Хранение в VictoriaMetrics, визуализация в Grafana.
- Готовый дашборд (импортируемый JSON).
- One-click установщик для ПК сотрудников.
- Диагностические скрипты.

## Стек
PowerShell (сбор/установка) · VictoriaMetrics · Grafana · JSON-дашборд.

## Структура
- `collect.ps1` — сборщик метрик
- `installer.template.ps1`, `*-Setup.bat` — установка на рабочие места
- `dashboard.json` — дашборд Grafana
- `Claude-Diag.bat`, `diag-payload.ps1` — диагностика

Статус: развёрнуто.
