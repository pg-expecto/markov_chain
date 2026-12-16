#!/bin/bash
# Copyright 2026 Ринат (pg_expecto)
# 
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
# 
# http://www.apache.org/licenses/LICENSE-2.0
# 
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# test.sh
# version 4.3
# Скрипт управления нагрузочным тестированием.
#
# Изменения версии 4.1:
#   - РЕЖИМ LOW: вместо load_test_start.sh запускается фоновая нагрузка
#     pgbench на тестовую базу pgbench_db (Шаг 2:
#     -c 3 -j 3 -R 150 -L 50 -T 86400 -P 60 -M prepared);
#   - добавлена периодическая очистка pgbench_history через TRUNCATE
#     (не чаще одного раза в CLEANUP_INTERVAL секунд, по умолчанию час);
#     TRUNCATE на маленькой тестовой таблице выполняется мгновенно и
#     не порождает мёртвых строк, в отличие от DELETE + VACUUM;
#   - защита от повторного запуска фоновой нагрузки (pgrep);
#   - перед запуском нагрузки в РЕЖИМЕ HIGH фоновая нагрузка pgbench
#     аккуратно останавливается (stop_bg_load), чтобы нагрузки не
#     накладывались друг на друга.
#
# Входной параметр: количество инцидентов в сутки (целое число > 0).
#
# */10 * * * * /postgres/pg_expecto/sh/load_test/test.sh 2 >> /postgres/pg_expecto/sh/load_test/test.log 2>&1

# Пути к вспомогательным скриптам
STOP_SCRIPT="/postgres/pg_expecto/sh/load_test/load_test_stop.sh"
START_SCRIPT="/postgres/pg_expecto/sh/load_test/load_test_start.sh"
PARAM_CONF="/postgres/pg_expecto/sh/load_test/param.conf"

# ----------------------------------------------------------------------
# Параметры фоновой нагрузки (Шаг 2)
# ----------------------------------------------------------------------
PGBENCH_DB_NAME="pgbench_db"       # тестовая база
PGBENCH_DB_USER="expecto_user"     # пользователь для подключения (скорректируйте при необходимости)
PGBENCH_HOST="localhost"
PGBENCH_CLIENTS=3                  # 3 сессии pgbench
PGBENCH_JOBS=3                     # 3 потока pgbench
# PGBENCH_RATE=150                   # целевая скорость ~150 tps (щадящий режим)
PGBENCH_RATE=50                   # целевая скорость ~50 tps (щадящий режим)
PGBENCH_LATENCY_LIMIT=50           # отставшие транзакции не отправляются на сервер
PGBENCH_DURATION=86400             # длительность фоновой нагрузки, сек (24 часа)
PGBENCH_REPORT_INTERVAL=60         # отчёт pgbench раз в минуту
BG_LOG="/postgres/pg_expecto/sh/load_test/pgbench_bg.log"

# ----------------------------------------------------------------------
# Параметры периодической очистки pgbench_history (Шаг 3)
# ----------------------------------------------------------------------
CLEANUP_INTERVAL=3600              # период очистки, сек (каждый час; можно чаще)
CLEANUP_STAMP="/postgres/pg_expecto/sh/load_test/last_history_cleanup.stamp"

# Параметры подключения к БД
DB_NAME="expecto_db"
DB_USER="expecto_user"

# ----------------------------------------------------------------------
# Функция: очистка pgbench_history с минимальным влиянием на СУБД.
# TRUNCATE на маленькой тестовой таблице занимает доли секунды и не
# требует последующего VACUUM — в отличие от DELETE, мёртвые строки не
# образуются. Функция вызывается при каждом запуске cron (каждые 10
# минут), но реальная очистка выполняется не чаще CLEANUP_INTERVAL.
# ----------------------------------------------------------------------
cleanup_history() {
    local now_ts last_ts

    now_ts=$(date +%s)
    last_ts=0
    if [ -f "$CLEANUP_STAMP" ]; then
        last_ts=$(cat "$CLEANUP_STAMP" 2>/dev/null)
        if ! [[ "$last_ts" =~ ^[0-9]+$ ]]; then
            last_ts=0
        fi
    fi

    if [ $((now_ts - last_ts)) -lt "$CLEANUP_INTERVAL" ]; then
        return 0
    fi

    if psql -h "$PGBENCH_HOST" -d "$PGBENCH_DB_NAME" -U "$PGBENCH_DB_USER" \
            -c "TRUNCATE pgbench_history;" >/dev/null 2>&1; then
        date +%s > "$CLEANUP_STAMP"
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"pgbench_history очищена (TRUNCATE), база $PGBENCH_DB_NAME"
    else
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Ошибка: не удалось очистить pgbench_history (база $PGBENCH_DB_NAME)" >&2
    fi
}

# ----------------------------------------------------------------------
# Функция: Шаг 2 — запуск фоновой нагрузки pgbench на базу pgbench_db.
# -R 150      — заданная скорость вместо режима "на максимум";
# -L 50       — перегруженный сервер не долбится отставшими транзакциями;
# -M prepared — меньше CPU на разбор и планирование запросов.
# Защита от повторного запуска: pgrep по командной строке.
# ----------------------------------------------------------------------
start_bg_load() {

#    if pgrep -f "pgbench .*${PGBENCH_DB_NAME}" >/dev/null 2>&1; then
#        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Фоновая нагрузка pgbench уже запущена"
#        return 0
#    fi
	
    nohup pgbench -h "$PGBENCH_HOST" -U "$PGBENCH_DB_USER" \
        -c "$PGBENCH_CLIENTS" -j "$PGBENCH_JOBS" \
        -R "$PGBENCH_RATE" -L "$PGBENCH_LATENCY_LIMIT" \
        -T "$PGBENCH_DURATION" -P "$PGBENCH_REPORT_INTERVAL" \
        -M prepared "$PGBENCH_DB_NAME" >> "$BG_LOG" 2>&1 &

    echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Фоновая нагрузка pgbench запущена (PID $!, база $PGBENCH_DB_NAME)"
}

# ----------------------------------------------------------------------
# Функция: остановка фоновой нагрузки pgbench (перед РЕЖИМОМ HIGH,
# чтобы искусственная нагрузка не накладывалась на фоновую).
# ----------------------------------------------------------------------
stop_bg_load() {
    if pgrep -f "pgbench .*${PGBENCH_DB_NAME}" >/dev/null 2>&1; then
        pkill -f "pgbench .*${PGBENCH_DB_NAME}"
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Фоновая нагрузка pgbench остановлена"
		"$STOP_SCRIPT"
    fi
}

# ----------------------------------------------------------------------
# Проверка входного параметра
# ----------------------------------------------------------------------
if [ $# -ne 1 ]; then
    echo "Ошибка: необходимо указать целевое количество инцидентов в сутки" >&2
    exit 1
fi

TARGET_INCIDENTS="$1"
if ! [[ "$TARGET_INCIDENTS" =~ ^[0-9]+$ ]] || [ "$TARGET_INCIDENTS" -eq 0 ]; then
    echo "Ошибка: целевое количество должно быть положительным целым числом" >&2
    exit 1
fi

PGBENCH_FLAG=`pgrep -f "pgbench .*${PGBENCH_DB_NAME}" | wc -l`

START_HOUR=9
END_HOUR=18

if [ "$START_HOUR" -lt 0 ] || [ "$START_HOUR" -gt 23 ] || \
   [ "$END_HOUR" -lt 0 ] || [ "$END_HOUR" -gt 23 ] || \
   [ "$START_HOUR" -gt "$END_HOUR" ]; then
    echo "Ошибка: некорректные продуктивные часы в markov_config: $START_HOUR-$END_HOUR" >&2
    exit 1
fi

CURRENT_HOUR=$(date +%H)
CURRENT_HOUR=$((10#$CURRENT_HOUR))

# ----------------------------------------------------------------------
# Периодическая очистка pgbench_history (Шаг 3) — не чаще CLEANUP_INTERVAL
# ----------------------------------------------------------------------
cleanup_history

# ----------------------------------------------------------------------
# НЕ ПРОДУКТИВНЫЙ ПЕРИОД
# ----------------------------------------------------------------------
if [ "$CURRENT_HOUR" -lt "$START_HOUR" ] || [ "$CURRENT_HOUR" -gt "$END_HOUR" ];
then
    echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"НЕ ПРОДУКТИВНЫЙ ПЕРИОД "

    if [ "$PGBENCH_FLAG" -ne 0 ];
    then
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Нагрузочный тест - запущен"
        test_mode=$(grep -c "low" "$PARAM_CONF")

        if [[ "$test_mode" == "1" ]]
        then
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"РЕЖИМ LOW"
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Выход"
            exit 0
        else
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Нагрузочный тест - запущен в режиме HIGH"
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Перезапуск теста в режиме LOW"

            if [ -x "$STOP_SCRIPT" ];
            then
                "$STOP_SCRIPT"
            else
                echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Ошибка: скрипт остановки '$STOP_SCRIPT' не найден или не исполняем" >&2
                exit 1
            fi

            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"ПАРАМЕТРЫ НАГРУЗОЧНОГО ТЕСТИРОВАНИЯ: РЕЖИМ LOW"
            cp /postgres/pg_expecto/sh/load_test/param.conf.low "$PARAM_CONF"			
            start_bg_load
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Выход"
            exit 0
        fi
    else
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Нагрузочный тест не запущен, запускаем ."
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"ПАРАМЕТРЫ НАГРУЗОЧНОГО ТЕСТИРОВАНИЯ: РЕЖИМ LOW"
        cp /postgres/pg_expecto/sh/load_test/param.conf.low "$PARAM_CONF"		
        start_bg_load
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Выход"
        exit 0
    fi
fi

# ----------------------------------------------------------------------
# ПРОДУКТИВНЫЙ ПЕРИОД
# ----------------------------------------------------------------------
echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"ПРОДУКТИВНЫЙ ПЕРИОД "

# ----------------------------------------------------------------------
# 1. Подсчёт записей за сегодня
# ----------------------------------------------------------------------
COUNT=$(psql -d "$DB_NAME" -U "$DB_USER" -t -A -c \
    "SELECT COUNT(*)
     FROM markov_chain_performance_incident
     WHERE start_timepoint >= date_trunc('day', now())
       AND start_timepoint < date_trunc('day', now()) + interval '1 day';" 2>/dev/null)

if ! [[ "$COUNT" =~ ^[0-9]+$ ]]; then
    echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Ошибка: не удалось получить количество записей из БД" >&2
    exit 1
fi

echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Текущее количество инцидентов за сегодня: $COUNT, целевое: $TARGET_INCIDENTS"
if [ "$COUNT" -ge "$TARGET_INCIDENTS" ]; 
then
    echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Целевое количество инцидентов - достигнуто"
	
    if [ "$PGBENCH_FLAG" -ne 0 ];
    then
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Нагрузочный тест - запущен"
        test_mode=$(grep -c "low" "$PARAM_CONF")

        if [[ "$test_mode" == "1" ]]
        then
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"РЕЖИМ LOW"
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Выход"
            exit 0
        else
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Нагрузочный тест - запущен в режиме HIGH"
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Перезапуск теста в режиме LOW"

            if [ -x "$STOP_SCRIPT" ];
            then
                "$STOP_SCRIPT"
            else
                echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Ошибка: скрипт остановки '$STOP_SCRIPT' не найден или не исполняем" >&2
                exit 1
            fi

            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"ПАРАМЕТРЫ НАГРУЗОЧНОГО ТЕСТИРОВАНИЯ: РЕЖИМ LOW"
            cp /postgres/pg_expecto/sh/load_test/param.conf.low "$PARAM_CONF"
			start_bg_load
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Выход"
            exit 0
        fi
    else
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Нагрузочный тест не запущен, запускаем ."
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"ПАРАМЕТРЫ НАГРУЗОЧНОГО ТЕСТИРОВАНИЯ: РЕЖИМ LOW"
        cp /postgres/pg_expecto/sh/load_test/param.conf.low "$PARAM_CONF"		
        start_bg_load
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Выход"
        exit 0
    fi	
fi

test_mode=$(grep -c "high" "$PARAM_CONF")
if [[ "$test_mode" == "0" ]]
then
    echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Нагрузочный тест - запущен в режиме LOW"
    echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Перезапуск теста в режиме HIGH"

    if [ -x "$STOP_SCRIPT" ];
    then
        "$STOP_SCRIPT"
    else
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Ошибка: скрипт остановки '$STOP_SCRIPT' не найден или не исполняем" >&2
        exit 1
    fi

    stop_bg_load

    if [ -x "$START_SCRIPT" ];
    then
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"ПАРАМЕТРЫ НАГРУЗОЧНОГО ТЕСТИРОВАНИЯ: РЕЖИМ HIGH"
        cp /postgres/pg_expecto/sh/load_test/param.conf.high "$PARAM_CONF"
        "$START_SCRIPT"
    else
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Ошибка: скрипт запуска '$START_SCRIPT' не найден или не исполняем" >&2
        exit 1
    fi
    echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Выход"
    exit 0
fi


# ----------------------------------------------------------------------
# 2. Если достигнуто целевое количество — остановить тест (только если он запущен)
# ----------------------------------------------------------------------
if [ "$COUNT" -ge "$TARGET_INCIDENTS" ]; then
    echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Целевое количество инцидентов - достигнуто"

    if [ "$PGBENCH_FLAG" -ne 0 ]; then
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Нагрузочный тест - запущен"
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Остановка теста"

        if [ -x "$STOP_SCRIPT" ];
        then
            "$STOP_SCRIPT"
        else
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Ошибка: скрипт остановки '$STOP_SCRIPT' не найден или не исполняем" >&2
            exit 1
        fi
    else
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Нагрузочный тест - НЕ запущен"
    fi

	echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"ПАРАМЕТРЫ НАГРУЗОЧНОГО ТЕСТИРОВАНИЯ: РЕЖИМ LOW"
    cp /postgres/pg_expecto/sh/load_test/param.conf.low "$PARAM_CONF"		
    start_bg_load
    echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Выход"    
else
    echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Целевое количество инцидентов - НЕ достигнуто"

    if [ "$PGBENCH_FLAG" -ne 0 ]; then
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Нагрузочный тест - запущен"
		
		test_mode=$(grep -c "high" "$PARAM_CONF")
		if [[ "$test_mode" == "1" ]]
        then
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"РЕЖИМ HIHGLOAD"
        else
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"РЕЖИМ LOWLOAD"		
		fi
		
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Выход"
        exit 0
    else
        echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Нагрузочный тест не запущен, запускаем (текущее количество $COUNT < $TARGET_INCIDENTS)."
        stop_bg_load

        if [ -x "$START_SCRIPT" ];
        then
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"ПАРАМЕТРЫ НАГРУЗОЧНОГО ТЕСТИРОВАНИЯ: РЕЖИМ HIGH"
            cp /postgres/pg_expecto/sh/load_test/param.conf.high "$PARAM_CONF"
            "$START_SCRIPT"
        else
            echo 'TIMESTAMP : '$(date "+%d-%m-%Y %H:%M:%S")':'"Ошибка: скрипт запуска '$START_SCRIPT' не найден или не исполняем" >&2
            exit 1
        fi
    fi
fi

exit 0
