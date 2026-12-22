# VPSCleanupInstaller

## Описание

Плановое обслуживание VPS: очистка журналов, пакетов, старых ядер и неиспользуемых ресурсов Docker. Поддерживает выбор категорий очистки, гибкое расписание и предварительный просмотр без удаления данных.

Поддерживаемые системы: Linux с apt/dnf; root, cron.

## Установка

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/VPSCleanupInstaller/main/VPSCleanupInstaller.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s")'
```

## Настройка

- **Расписание:** ежедневно, еженедельно (день недели) или ежемесячно (число месяца); время ЧЧ:ММ.
- **Журналы:** срок хранения архивов journald, максимальный размер архивов в МБ и срок хранения архивов security-логов.
- **Категории очистки:** удаление ненужных пакетов, старых ядер, остановленных контейнеров, неиспользуемых образов, сетей и кэша Docker — включить или отключить соответствующие категории.
- **Тома Docker:** при включённой очистке Docker `none` — сохранять; `anonymous` — удалять неиспользуемые анонимные; `all` — все неиспользуемые. Удаление данных необратимо.

## Удаление

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/VPSCleanupInstaller/main/VPSCleanupInstaller.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s") --uninstall'
```

## Файлы и службы

| Путь | Назначение |
|---|---|
| `/etc/vps-cleanup/cleanup.conf` | Конфигурация |
| `/usr/local/bin/vps-cleanup.sh` | Выполнение очистки |
| `/var/backups/vps-cleanup/` | Временные резервные копии для отката при ошибках |
| `/var/log/vps_cleanup.log` | Журнал очистки |
| `/etc/logrotate.d/vps-cleanup` | Ротация журнала |

| Служба | Назначение |
|---|---|
| `cron` | Запуск по расписанию |
| `logrotate` | Ротация журнала |

## Диагностика

Команды установленного `/usr/local/bin/vps-cleanup.sh`:

- `--dry-run` — предварительный план без удаления.
- `--status` — настройки и расписание.

```bash
# Настройки и состояние расписания
sudo /usr/local/bin/vps-cleanup.sh --status

# Предварительный план очистки
sudo /usr/local/bin/vps-cleanup.sh --dry-run

# Задания cron
sudo crontab -l

# Журнал очистки
sudo tail -n 50 /var/log/vps_cleanup.log
```

Ручное обслуживание:

```bash
# Ручная очистка согласно настройкам
sudo /usr/local/bin/vps-cleanup.sh run
```

Параметр `--scheduled` используется в задании cron для очистки с журналированием.
