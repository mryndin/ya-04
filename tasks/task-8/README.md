# Архитектурный документ: Стратегия выявления и устранения "горячих" шардов в MongoDB

**Версия:** 1.0
**Статус:** Утверждено
**Дата:** 2024-05-24
**Проект:** Онлайн-магазин «Мобильный мир» (Black Friday Readiness)

## 1. Цель документа

Данный документ описывает стратегию мониторинга, выявления и автоматического/полуавтоматического устранения дисбаланса нагрузки («горячих» шардов) в кластере MongoDB. Цель — обеспечить равномерное распределение данных и запросов, предотвратить перегрузку отдельных узлов во время высоких нагрузок (например, в "черную пятницу") и гарантировать отказоустойчивость сервиса.

## 2. Текущая проблема и анализ

**Проблема:** Категория «Электроника» генерирует ~70% всех запросов к БД, что приводит к перегрузке одного из шардов, на котором хранится эта категория.

**Коренная причина:**
- **Стратегия шардирования:** Используется ключ `{ category: 1, _id: 1 }`. Это означает, что все документы с одинаковым значением `category` попадают на один и тот же шард. Такой ключ называется **range-based**.
- **Неравномерное распределение запросов:** Данные распределены равномерно (по категориям), но нагрузка — нет. Шард, отвечающий за `category: "electronics"`, обрабатывает непропорционально большую долю трафика.
- **Отсутствие мониторинга на уровне шардов:** Команда не видела метрик нагрузки на отдельные узлы, поэтому проблема оставалась скрытой до наступления сбоя.

## 3. Требования к консистентности данных

Для определения стратегии работы с шардами и выбора read preference необходимо понимать требования к консистентности данных для разных операций.

| Коллекция | Тип операций | Допустимая задержка | Read Preference | Обоснование |
|:---|:---|:---:|:---|:---|
| **products** | Поиск и фильтрация | 5-10 секунд | secondary | Пользователь может не увидеть только что добавленный товар, но это не критично |
| **products** | Описание товара | 1-2 секунды | secondary | Цена и описание должны быть актуальными, небольшая задержка допустима |
| **products** | Проверка остатков | < 500 мс | primary | Продажа последнего экземпляра требует точных данных |
| **orders** | История заказов | 5-10 секунд | secondary | Пользователь не ждёт мгновенного появления заказа в истории |
| **orders** | Статус заказа | < 1 секунды | primary | Пользователь активно отслеживает статус |
| **carts** | Все операции | < 100 мс | primary | Корзина должна быть строго консистентной |

## 4. Метрики мониторинга для выявления "горячих" шардов

Для эффективного отслеживания состояния шардов необходимо настроить сбор следующих метрик. Их можно получать с помощью команд `db.serverStatus()`, `sh.status()`, `db.stats()` и агрегировать через системы мониторинга (Prometheus + Grafana, Datadog, Zabbix).

### 4.1. Операционные метрики (Query/Operation Load)
*Эти метрики являются ключевыми для выявления "горячих" шардов в реальном времени.*

| Метрика | Описание | Способ получения | Порог срабатывания | Индикатор проблемы |
|:---|:---|:---|:---|:---|
| **opcounters** | Количество операций (вставка, запрос, обновление, удаление) в секунду на каждом шарде | `db.serverStatus().opcounters` на каждом узле | Отклонение > 30% от среднего | Резкое превышение средних значений на одном из шардов |
| **Количество активных соединений** | Количество открытых подключений к каждому mongod процессу | `db.serverStatus().connections` | > 80% от максимума | Рост числа соединений только к одному шарду |
| **Время выполнения запросов** | Среднее и 95-й перцентиль (p95) времени выполнения запросов | Профилировщик MongoDB, агрегация логов | p95 > 200 мс | Высокое время ответа на одном шарде при нормальном времени на других |
| **Загрузка операций по категориям** | Количество запросов к товарам каждой категории | Агрегация логов запросов | 70% запросов на одну категорию | Непропорциональная нагрузка из-за популярной категории |

### 4.2. Метрики распределения данных (Data Distribution)
*Эти метрики показывают, насколько равномерно данные разбиты на чанки.*

| Метрика | Описание | Способ получения | Порог срабатывания | Индикатор проблемы |
|:---|:---|:---|:---|:---|
| **Распределение чанков по шардам** | Количество чанков на каждом шарде для коллекции products | `sh.status()` или `db.getSiblingDB("config").chunks.aggregate([{$group:{_id:"$shard", count:{$sum:1}}}])` | Соотношение max/min > 1.5 | Сильный перекос в количестве чанков |
| **Размер данных на шарде** | Объем данных (в байтах), занимаемый коллекцией products на каждом шарде | `db.stats().dataSize` на каждом шарде | Соотношение max/min > 1.5 | Неравномерный объем данных |
| **Размер чанков** | Распределение размеров чанков | `db.getSiblingDB("config").chunks.find({ ns: "mobile_mir.products" })` | Наличие чанков > 50MB | Слишком большие чанки сложно перемещать |
| **Количество документов на шарде** | Количество документов в коллекции products на каждом шарде | Прямой запрос к каждому шарду | Соотношение max/min > 1.5 | Неравномерное распределение документов |
| **Распределение популярных категорий** | Количество товаров из категории electronics на каждом шарде | `db.products.countDocuments({category:"electronics"})` на каждом шарде | Соотношение max/min > 1.5 | "Горячая" категория сконцентрирована на одном шарде |

### 4.3. Системные метрики (Resource Utilization)
*Эти метрики показывают физическую нагрузку на серверы, где работают шарды.*

| Метрика | Описание | Способ получения | Порог срабатывания | Индикатор проблемы |
|:---|:---|:---|:---|:---|
| **CPU Usage** | Загрузка процессора на нодах, где запущены шарды | Docker stats, cAdvisor, системные утилиты | > 80% в течение 5 минут | Загрузка CPU на одном из шардов приближается к 100% |
| **Disk I/O** | Скорость чтения/записи на диск и время ожидания ввода-вывода | iostat, Docker stats | > 1000 IOPS или > 100 мс ожидания | Высокая дисковая активность на одном узле |
| **Memory Usage** | Использование оперативной памяти (Working Set) | `db.serverStatus().mem`, системные утилиты | > 90% или наличие swap | Нехватка памяти, активная работа swap |
| **Network Traffic** | Входящий/исходящий трафик на каждом шарде | `db.serverStatus().network` | Отклонение > 30% от среднего | Неравномерное распределение сетевой нагрузки |

### 4.4. Метрики балансировщика (Balancer Metrics)
*Эти метрики показывают эффективность работы балансировщика.*

| Метрика | Описание | Способ получения | Порог срабатывания | Индикатор проблемы |
|:---|:---|:---|:---|:---|
| **Статус балансировщика** | Включен/выключен | `sh.getBalancerState()` | false | Балансировщик отключен |
| **Активные перемещения** | Количество чанков в процессе перемещения | `db.getSiblingDB("config").locks.findOne({_id:"balancer"})` | > 0 в течение часа | Длительные перемещения |
| **Время последнего перемещения** | Когда последний раз перемещался чанк | `db.getSiblingDB("config").changelog.find({what:"moveChunk.commit"}).sort({time:-1}).limit(1)` | > 24 часа | Балансировщик не работает |
| **Количество перемещений за период** | Сколько чанков перемещено за последний час | `db.getSiblingDB("config").changelog.count({what:"moveChunk.commit", time:{$gt:new Date(Date.now()-3600000)}})` | 0 при дисбалансе | Балансировщик не справляется |

## 5. Механизмы автоматического перераспределения данных

Стандартный балансировщик MongoDB перераспределяет чанки, чтобы выровнять их **количество**, но не **нагрузку**. Для решения проблемы "горячих" категорий предлагаются следующие механизмы.

### 5.1. Выбор оптимального ключа шардирования (Prevention)
*Это самое важное архитектурное решение, которое нужно принять для предотвращения проблемы в будущем.*

**Текущий ключ:** `{ category: 1, _id: 1 }` (не подходит, т.к. "бьет" мимо нагрузки).

**Рекомендуемые альтернативы:**

| Ключ шардирования | Плюсы | Минусы | Применимость для "Мобильного мира" |
|:---|:---|:---|:---|
| **Hashed по `_id`** | Идеальное равномерное распределение данных и запросов на запись | Диапазонные запросы направляются на все шарды (broadcast) | Частично, но broadcast-запросы могут создать нагрузку |
| **Составной hashed `{ category: "hashed", _id: 1 }`** | Равномерное распределение данных популярной категории, таргетированные запросы по category | Более сложный ключ, требует понимания принципов работы hashed индексов | **РЕКОМЕНДУЕТСЯ** - идеально решает проблему |

**Вывод:** Рекомендуется использовать **составной хешированный ключ `{ category: "hashed", _id: 1 }`**. Это обеспечит распределение нагрузки от популярной категории и сохранит эффективность запросов по категории.

### 5.2. Настройка порогов балансировки (Thresholds)

Для автоматического реагирования на дисбаланс необходимо настроить следующие пороги:

```javascript
// Установка размера чанка (по умолчанию 64MB)
// Чем меньше размер, тем активнее балансировка
db.getSiblingDB('config').settings.update(
  { _id: 'chunksize' },
  { $set: { value: 32 } }, // 32MB - оптимально для средних нагрузок
  { upsert: true }
);

// Настройка окна балансировки (активна ночью)
db.getSiblingDB('config').settings.update(
  { _id: 'balancer' },
  { $set: { activeWindow: { start: "01:00", end: "05:00" } } },
  { upsert: true }
);

// Включение балансировщика
sh.startBalancer();
```
### 5.3. Ручное и полуавтоматическое управление чанками (Re-balancing)
Если автоматический балансировщик не справляется, можно управлять чанками вручную.

|Механизм| Команда |	Описание |	Когда применять |
|:---|:---|:---|:---|
|Split (разделение)	| sh.splitAt('mobile_mir.products', { category: 'electronics', _id: ObjectId() })	| Разделение большого чанка на два меньших	| При обнаружении чанков > 50MB|
|SplitFind	|sh.splitFind('mobile_mir.products', { category: 'electronics' })	|Найти и разделить чанк с данными electronics	|При концентрации популярной категории|
|Move (перемещение)	|sh.moveChunk('mobile_mir.products', { category: 'electronics', _id: ObjectId("...") }, 'rs2')	|Перемещение чанка на другой шард	|При сильном дисбалансе нагрузки|
Balancer Window	|db.settings.update({ _id: 'balancer' }, { $set: { activeWindow: { start: '02:00', end: '06:00' } } }, { upsert: true })	|Настройка окна балансировки|	Для ограничения нагрузки в пиковые часы|
|Merge (объединение)	|sh.mergeChunks('mobile_mir.products', [ { category: 'electronics', _id: minId }, { category: 'electronics', _id: maxId } ])	|Объединение мелких чанков	|При избыточном количестве чанков|

5.4. Автоматизация с помощью внешнего скрипта-наблюдателя
Сам MongoDB не умеет перемещать чанки на основе нагрузки. Предлагается скрипт-наблюдатель, который:

Собирает метрики нагрузки с каждого шарда

Анализирует распределение популярных категорий

При превышении порогов запускает перемещение чанков

```python
import schedule
import time
import logging
from pymongo import MongoClient
from datetime import datetime

# Настройка логирования
logging.basicConfig(
    level=logging.INFO,
    format='%(asctime)s - %(levelname)s - %(message)s',
    handlers=[
        logging.FileHandler('balancer.log'),
        logging.StreamHandler()
    ]
)

class ShardBalancer:
    def __init__(self, mongos_uri="mongodb://mongos:27017/"):
        self.mongos_uri = mongos_uri
        self.client = None
        self.thresholds = {
            'chunk_ratio': 1.5,        # Соотношение количества чанков
            'data_ratio': 1.5,          # Соотношение объема данных
            'opcounters_ratio': 2.0,     # Соотношение операций
            'hot_category': 'electronics', # "Горячая" категория
            'hot_category_threshold': 0.6 # 60% запросов на одну категорию
        }
    
    def connect(self):
        """Подключение к mongos"""
        try:
            self.client = MongoClient(self.mongos_uri)
            self.client.admin.command('ping')
            logging.info("Подключение к mongos установлено")
            return True
        except Exception as e:
            logging.error(f"Ошибка подключения к mongos: {e}")
            return False
    
    def get_shard_list(self):
        """Получение списка шардов"""
        try:
            config = self.client.config
            shards = list(config.shards.find())
            logging.info(f"Найдено шардов: {len(shards)}")
            return shards
        except Exception as e:
            logging.error(f"Ошибка получения списка шардов: {e}")
            return []
    
    def get_shard_loads(self):
        """Сбор метрик нагрузки со всех шардов"""
        shard_loads = {}
        shards = self.get_shard_list()
        
        for shard in shards:
            shard_id = shard['_id']
            shard_host = shard['host'].split('/')[1]  # rs1/shard11:27018 -> shard11:27018
            
            try:
                shard_client = MongoClient(shard_host)
                server_status = shard_client.admin.command('serverStatus')
                opcounters = server_status['opcounters']
                
                total_ops = opcounters['insert'] + opcounters['query'] + \
                           opcounters['update'] + opcounters['delete']
                
                shard_loads[shard_id] = {
                    'host': shard_host,
                    'total_ops': total_ops,
                    'connections': server_status['connections']['current'],
                    'mem_resident': server_status['mem']['resident']
                }
                shard_client.close()
                logging.debug(f"Шард {shard_id}: {total_ops} ops")
                
            except Exception as e:
                logging.error(f"Ошибка сбора метрик с {shard_id}: {e}")
        
        return shard_loads
    
    def get_chunk_distribution(self, collection='mobile_mir.products'):
        """Получение распределения чанков по шардам"""
        try:
            config = self.client.config
            pipeline = [
                {"$match": {"ns": collection}},
                {"$group": {"_id": "$shard", "count": {"$sum": 1}}}
            ]
            chunks = list(config.chunks.aggregate(pipeline))
            
            distribution = {c['_id']: c['count'] for c in chunks}
            logging.info(f"Распределение чанков: {distribution}")
            return distribution
        except Exception as e:
            logging.error(f"Ошибка получения распределения чанков: {e}")
            return {}
    
    def get_hot_category_distribution(self, category='electronics'):
        """Получение распределения популярной категории по шардам"""
        distribution = {}
        shards = self.get_shard_list()
        
        for shard in shards:
            shard_id = shard['_id']
            shard_host = shard['host'].split('/')[1]
            
            try:
                shard_client = MongoClient(shard_host)
                shard_db = shard_client.get_database('mobile_mir')
                count = shard_db.products.count_documents({'category': category})
                distribution[shard_id] = count
                shard_client.close()
            except Exception as e:
                logging.error(f"Ошибка получения данных с {shard_id}: {e}")
        
        logging.info(f"Распределение {category}: {distribution}")
        return distribution
    
    def analyze_balance(self):
        """Анализ балансировки и выявление проблем"""
        issues = []
        
        # 1. Проверка распределения чанков
        chunk_dist = self.get_chunk_distribution()
        if chunk_dist and len(chunk_dist) > 1:
            counts = list(chunk_dist.values())
            max_count = max(counts)
            min_count = min(counts)
            ratio = max_count / min_count
            
            if ratio > self.thresholds['chunk_ratio']:
                issues.append({
                    'type': 'chunk_imbalance',
                    'ratio': ratio,
                    'threshold': self.thresholds['chunk_ratio'],
                    'message': f"Дисбаланс чанков: {max_count} vs {min_count} (ratio={ratio:.2f})"
                })
        
        # 2. Проверка распределения "горячей" категории
        hot_dist = self.get_hot_category_distribution(self.thresholds['hot_category'])
        if hot_dist and len(hot_dist) > 1:
            counts = list(hot_dist.values())
            max_count = max(counts)
            min_count = min(counts)
            ratio = max_count / min_count
            
            if ratio > self.thresholds['chunk_ratio']:
                issues.append({
                    'type': 'hot_category_imbalance',
                    'ratio': ratio,
                    'threshold': self.thresholds['chunk_ratio'],
                    'message': f"Категория {self.thresholds['hot_category']} сконцентрирована: {max_count} vs {min_count} (ratio={ratio:.2f})"
                })
        
        # 3. Проверка нагрузки
        load_dist = self.get_shard_loads()
        if load_dist and len(load_dist) > 1:
            ops = [d['total_ops'] for d in load_dist.values()]
            max_ops = max(ops)
            min_ops = min(ops)
            ratio = max_ops / min_ops if min_ops > 0 else float('inf')
            
            if ratio > self.thresholds['opcounters_ratio']:
                issues.append({
                    'type': 'load_imbalance',
                    'ratio': ratio,
                    'threshold': self.thresholds['opcounters_ratio'],
                    'message': f"Дисбаланс нагрузки: {max_ops} vs {min_ops} ops (ratio={ratio:.2f})"
                })
        
        return issues
    
    def rebalance_chunks(self):
        """Автоматическое перераспределение чанков"""
        issues = self.analyze_balance()
        
        if not issues:
            logging.info("Балансировка в норме, действия не требуются")
            return
        
        for issue in issues:
            logging.warning(f"Обнаружена проблема: {issue['message']}")
            
            if issue['type'] == 'hot_category_imbalance':
                self.rebalance_hot_category()
            elif issue['type'] == 'chunk_imbalance':
                self.force_split()
    
    def rebalance_hot_category(self):
        """Перераспределение "горячей" категории"""
        try:
            category = self.thresholds['hot_category']
            config = self.client.config
            
            # Находим чанки с electronics на перегруженном шарде
            chunk_dist = self.get_chunk_distribution()
            if not chunk_dist:
                return
            
            # Определяем наименее загруженный шард
            load_dist = self.get_shard_loads()
            if not load_dist:
                return
            
            least_loaded = min(load_dist.items(), key=lambda x: x[1]['total_ops'])[0]
            
            # Находим чанки с electronics
            chunks = list(config.chunks.find({
                "ns": "mobile_mir.products",
                "min.category": category
            }).limit(2))
            
            for chunk in chunks:
                try:
                    find_key = chunk['min']
                    self.client.admin.command({
                        'moveChunk': "mobile_mir.products",
                        'find': find_key,
                        'to': least_loaded
                    })
                    logging.info(f"Чанк {chunk['_id']} перемещен на {least_loaded}")
                    
                    # Ждем между перемещениями
                    time.sleep(5)
                    
                except Exception as e:
                    logging.error(f"Ошибка перемещения чанка: {e}")
                    
        except Exception as e:
            logging.error(f"Ошибка в rebalance_hot_category: {e}")
    
    def force_split(self):
        """Принудительное разделение чанков"""
        try:
            # Уменьшаем размер чанка для активации сплита
            self.client.config.settings.update_one(
                {"_id": "chunksize"},
                {"$set": {"value": 16}},
                upsert=True
            )
            logging.info("Размер чанка временно уменьшен до 16MB")
            
            # Запускаем балансировщик
            self.client.admin.command('balancerStart')
            
        except Exception as e:
            logging.error(f"Ошибка force_split: {e}")
    
    def run_diagnostics(self):
        """Запуск полной диагностики"""
        logging.info("=" * 60)
        logging.info("ЗАПУСК ДИАГНОСТИКИ ШАРДОВ")
        logging.info("=" * 60)
        
        # 1. Список шардов
        shards = self.get_shard_list()
        logging.info(f"Шарды: {[s['_id'] for s in shards]}")
        
        # 2. Распределение чанков
        chunk_dist = self.get_chunk_distribution()
        logging.info(f"Чанки: {chunk_dist}")
        
        # 3. Распределение "горячей" категории
        hot_dist = self.get_hot_category_distribution()
        logging.info(f"Electronics: {hot_dist}")
        
        # 4. Нагрузка
        load_dist = self.get_shard_loads()
        logging.info(f"Нагрузка (ops): { {k: v['total_ops'] for k, v in load_dist.items()} }")
        
        # 5. Анализ проблем
        issues = self.analyze_balance()
        if issues:
            logging.warning("Обнаружены проблемы:")
            for issue in issues:
                logging.warning(f"  - {issue['message']}")
        else:
            logging.info("✅ Проблем не обнаружено")
        
        logging.info("=" * 60)
        
        return issues

# Основной цикл
def main():
    balancer = ShardBalancer()
    
    if not balancer.connect():
        logging.error("Не удалось подключиться к mongos")
        return
    
    # Запуск диагностики при старте
    balancer.run_diagnostics()
    
    # Периодическая проверка
    schedule.every(5).minutes.do(balancer.rebalance_chunks)
    schedule.every(1).hour.do(balancer.run_diagnostics)
    
    logging.info("Запуск наблюдателя...")
    
    while True:
        schedule.run_pending()
        time.sleep(60)

if __name__ == "__main__":
    main()
```
5.5. Интеграция с системами мониторинга
Для интеграции с Prometheus можно использовать экспортер метрик:

```python
from prometheus_client import start_http_server, Gauge
import time

# Метрики Prometheus
chunk_distribution = Gauge('mongodb_chunks_per_shard', 'Chunks per shard', ['shard'])
data_size = Gauge('mongodb_data_size_bytes', 'Data size per shard', ['shard'])
operations_rate = Gauge('mongodb_operations_rate', 'Operations per second', ['shard'])
hot_category_distribution = Gauge('mongodb_hot_category_distribution', 'Hot category items per shard', ['shard', 'category'])

def collect_metrics():
    """Сбор метрик для Prometheus"""
    balancer = ShardBalancer()
    balancer.connect()
    
    while True:
        # Сбор распределения чанков
        chunks = balancer.get_chunk_distribution()
        for shard, count in chunks.items():
            chunk_distribution.labels(shard=shard).set(count)
        
        # Сбор "горячей" категории
        hot_dist = balancer.get_hot_category_distribution()
        for shard, count in hot_dist.items():
            hot_category_distribution.labels(shard=shard, category='electronics').set(count)
        
        # Сбор нагрузки
        load = balancer.get_shard_loads()
        for shard, data in load.items():
            operations_rate.labels(shard=shard).set(data['total_ops'])
        
        time.sleep(15)

# Запуск HTTP сервера для Prometheus
start_http_server(8000)
collect_metrics()
```
5.6. Автоматические действия при обнаружении дисбаланса
|Уровень дисбаланса	|Соотношение max/min	|Действие|
|:---|:---|:---|
|Норма	|< 1.2	|Только мониторинг|
|Предупреждение	|1.2 - 1.5	|Логирование, уведомление в Telegram/Slack|
|Критично	|1.5 - 2.0	|Автоматическое уменьшение размера чанка, запуск splitFind|
|Авария	|> 2.0	|Автоматическое перемещение чанков на свободные шарды|

# 6. Скрипты инициализации
## 6.1. setup.js - Инициализация кластера с правильным шардированием
```javascript
// Скрипт настройки MongoDB с правильным шардированием
// ===========================================================

print("============================================================");
print("    НАСТРОЙКА MONGODB С ПРАВИЛЬНЫМ ШАРДИРОВАНИЕМ");
print("============================================================\n");

// ============================================================
// Этап 1: Инициализация базы данных
// ============================================================
print("Этап 1: Инициализация базы данных...\n");

// 1. Подключение к базе данных
db = db.getSiblingDB('mobile_mir');

// 2. Очистка существующих коллекций
print("Очистка старых коллекций...");
db.products.drop();
db.orders.drop();
db.carts.drop();

// 3. Создание коллекций
print("Создание коллекций...");
db.createCollection('products');
db.createCollection('orders');
db.createCollection('carts');

// 4. Настройка шардирования с правильным ключом
print("Настройка шардирования...");
sh.enableSharding('mobile_mir');

// Составной хешированный ключ для равномерного распределения
sh.shardCollection('mobile_mir.products', { category: "hashed", _id: 1 });
sh.shardCollection('mobile_mir.orders', { user_id: 'hashed' });
sh.shardCollection('mobile_mir.carts', { user_id: 'hashed' });

// 5. Создание индексов
print("Создание индексов...");
db.products.createIndex({ category: 1, price: 1 });
db.products.createIndex({ name: 1 });
db.products.createIndex({ price: 1 });

db.orders.createIndex({ user_id: 1, order_date: -1 });
db.orders.createIndex({ status: 1, order_date: 1 });
db.orders.createIndex({ geo_zone: 1, order_date: -1 });

db.carts.createIndex({ user_id: 1, status: 1 });
db.carts.createIndex({ session_id: 1, status: 1 });
db.carts.createIndex({ expires_at: 1 }, { expireAfterSeconds: 0 });

print("[OK] Инициализация завершена\n");

// ============================================================
// Этап 2: Предварительная настройка балансировщика
// ============================================================
print("Этап 2: Предварительная настройка балансировщика...\n");

print("Устанавливаем размер чанка 32MB...");
db.getSiblingDB('config').settings.update(
  { _id: 'chunksize' },
  { $set: { value: 32 } },
  { upsert: true }
);
print("Размер чанка установлен на 32MB\n");

print("Настраиваем окно балансировки (01:00-05:00)...");
db.getSiblingDB('config').settings.update(
  { _id: 'balancer' },
  { $set: { activeWindow: { start: "01:00", end: "05:00" } } },
  { upsert: true }
);
print("Окно балансировки настроено\n");

print("Включаем балансировщик...");
sh.startBalancer();
print("Балансировщик запущен\n");

print("Ждем 3 секунды...");
sleep(3000);
print("");

// ============================================================
// Этап 3: ДОБАВЛЕНИЕ ТЕСТОВЫХ ДАННЫХ
// ============================================================
print("============================================================");
print("    ЭТАП 3: ДОБАВЛЕНИЕ ТЕСТОВЫХ ДАННЫХ");
print("============================================================\n");

print("Генерация товаров...");
var products = [];
var categories = ['electronics', 'audio', 'books', 'home', 'sports', 'toys', 'clothing', 'tools'];

// Создаем перекос: 30% товаров в electronics, 70% запросов к ним
for (var i = 1; i <= 1000; i++) {
  var cat;
  if (i <= 300) {
    cat = 'electronics';
  } else {
    var remainingCats = categories.filter(c => c !== 'electronics');
    cat = remainingCats[Math.floor(Math.random() * remainingCats.length)];
  }
  
  // Увеличиваем размер документа для создания нескольких чанков
  var description = Array(10000).fill('x').join('');
  
  products.push({
    name: 'Товар ' + i,
    category: cat,
    price: Math.floor(Math.random() * 90000) + 1000,
    stock: {
      msk: Math.floor(Math.random() * 100) + 10,
      spb: Math.floor(Math.random() * 80) + 5
    },
    description: description,
    created_at: new Date(),
    popularity: Math.floor(Math.random() * 1000)
  });
  
  if (i % 100 == 0) {
    db.products.insertMany(products);
    products = [];
    print('Добавлено ' + i + ' товаров');
  }
}
if (products.length > 0) {
  db.products.insertMany(products);
}

// 2. Создание заказов (70% на electronics)
print("\nСоздание заказов...");
var p = db.products.find().toArray();

for (var i = 0; i < 200; i++) {
  var prod;
  if (Math.random() < 0.7) {
    var electronicsProds = p.filter(item => item.category === 'electronics');
    prod = electronicsProds[Math.floor(Math.random() * electronicsProds.length)];
  } else {
    prod = p[Math.floor(Math.random() * p.length)];
  }
  
  db.orders.insertOne({
    user_id: 1000 + i,
    order_date: new Date(Date.now() - Math.random() * 30 * 24 * 60 * 60 * 1000),
    geo_zone: Math.random() > 0.5 ? 'msk' : 'spb',
    status: ['new', 'processing', 'shipped', 'delivered'][Math.floor(Math.random() * 4)],
    items: [{
      product_id: prod._id,
      name: prod.name,
      price: prod.price,
      quantity: Math.floor(Math.random() * 3) + 1,
      category: prod.category
    }],
    total_amount: prod.price * (Math.floor(Math.random() * 3) + 1)
  });
  
  if (i % 50 == 0) {
    print('Создано ' + i + ' заказов');
  }
}
print('Заказы созданы');

// 3. Создание корзин
print("\nСоздание корзин...");
for (var i = 0; i < 50; i++) {
  var prod = p[Math.floor(Math.random() * p.length)];
  db.carts.insertOne({
    user_id: Math.random() > 0.3 ? 2000 + i : null,
    session_id: 'sess_' + i,
    status: Math.random() > 0.2 ? 'active' : 'abandoned',
    items: [{ product_id: prod._id, quantity: Math.floor(Math.random() * 3) + 1 }],
    created_at: new Date(Date.now() - Math.random() * 7 * 24 * 60 * 60 * 1000),
    updated_at: new Date(),
    expires_at: new Date(Date.now() + 7 * 24 * 60 * 60 * 1000)
  });
  
  if (i % 20 == 0) {
    print('Создано ' + i + ' корзин');
  }
}
print('Корзины созданы');

// 4. Статистика
print("\n================================================");
print('СТАТИСТИКА ПОСЛЕ ДОБАВЛЕНИЯ');
print("================================================");
var totalProducts = db.products.countDocuments();
var totalOrders = db.orders.countDocuments();
var totalCarts = db.carts.countDocuments();
print('Товаров: ' + totalProducts);
print('Заказов: ' + totalOrders);
print('Корзин: ' + totalCarts);

print('\nРаспределение товаров по категориям:');
db.products.aggregate([
  { $group: { _id: "$category", count: { $sum: 1 } } },
  { $sort: { count: -1 } }
]).forEach(stat => {
  print('  ' + stat._id + ': ' + stat.count + ' товаров');
});

// ============================================================
// Этап 4: Диагностика
// ============================================================
print("\n============================================================");
print("    ДИАГНОСТИКА РАСПРЕДЕЛЕНИЯ ДАННЫХ ПО ШАРДАМ");
print("============================================================\n");

// 1. Список шардов
print("1. СПИСОК ШАРДОВ:");
var shards = db.adminCommand({ listShards: 1 }).shards;
if (shards) {
  shards.forEach(function(shard) {
    print('  ' + shard._id + ': ' + shard.host);
  });
}
print("");

// 2. Распределение чанков
print("2. РАСПРЕДЕЛЕНИЕ ЧАНКОВ:");
var productChunks = db.getSiblingDB('config').chunks.aggregate([
  { $match: { ns: 'mobile_mir.products' } },
  { $group: { _id: '$shard', count: { $sum: 1 } } }
]).toArray();

if (productChunks.length == 0) {
  print('  ⚠️ Нет чанков');
} else {
  productChunks.forEach(function(c) {
    print('  ' + c._id + ': ' + c.count + ' чанков');
  });
}
print("");

// 3. Распределение electronics по шардам
print("3. РАСПРЕДЕЛЕНИЕ ELECTRONICS:");
var total = db.products.countDocuments({ category: 'electronics' });
print('  Всего товаров electronics: ' + total);

var shardHosts = {
  rs1: 'shard11:27018',
  rs2: 'shard21:27018'
};

for (var shard in shardHosts) {
  try {
    var conn = new Mongo(shardHosts[shard]);
    var shardDB = conn.getDB('mobile_mir');
    var count = shardDB.products.countDocuments({ category: 'electronics' });
    var percent = ((count / total) * 100).toFixed(2);
    print('  ' + shard + ': ' + count + ' товаров (' + percent + '%)');
    conn.close();
  } catch(e) {
    print('  ' + shard + ': ошибка подключения');
  }
}
print("");

// 4. Статус балансировщика
print("4. СТАТУС БАЛАНСИРОВЩИКА:");
print('  sh.getBalancerState(): ' + sh.getBalancerState());

var settings = db.getSiblingDB('config').settings.findOne({ _id: 'balancer' });
if (settings && settings.activeWindow) {
  print('  activeWindow: ' + settings.activeWindow.start + ' - ' + settings.activeWindow.end);
}
print("");

print("\n============================================================");
print("    НАСТРОЙКА ЗАВЕРШЕНА");
print("============================================================\n");
```
## 6.2. setup.bat - Пакетный файл для Windows
```batch
@echo off
chcp 65001 >nul
title Настройка MongoDB с правильным шардированием

echo ============================================================
echo    НАСТРОЙКА MONGODB С ПРАВИЛЬНЫМ ШАРДИРОВАНИЕМ
echo ============================================================
echo.

REM Проверка наличия docker-compose
where docker-compose >nul 2>&1
if %errorlevel% neq 0 (
    echo [ERROR] docker-compose не найден
    pause
    exit /b 1
)

REM Проверка запущенных контейнеров
echo Проверка доступности mongos...
docker compose ps mongos | findstr "Up" >nul
if %errorlevel% neq 0 (
    echo [ERROR] mongos не запущен. Запустите контейнеры командой:
    echo docker compose up -d
    pause
    exit /b 1
)
echo [OK] mongos доступен
echo.

REM ============================================================
REM Этап 1: Создание скрипта инициализации
REM ============================================================
echo Этап 1: Создание скрипта инициализации...
echo.

if exist init.js del init.js

echo // Скрипт инициализации MongoDB с правильным шардированием > init.js
echo // =========================================================== >> init.js
echo. >> init.js
echo // 1. Подключение к базе данных >> init.js
echo db = db.getSiblingDB('mobile_mir'); >> init.js
echo. >> init.js
echo // 2. Очистка существующих коллекций >> init.js
echo print("Очистка старых коллекций..."); >> init.js
echo db.products.drop(); >> init.js
echo db.orders.drop(); >> init.js
echo db.carts.drop(); >> init.js
echo. >> init.js
echo // 3. Создание коллекций >> init.js
echo print("Создание коллекций..."); >> init.js
echo db.createCollection('products'); >> init.js
echo db.createCollection('orders'); >> init.js
echo db.createCollection('carts'); >> init.js
echo. >> init.js
echo // 4. Настройка шардирования с правильным ключом >> init.js
echo print("Настройка шардирования..."); >> init.js
echo sh.enableSharding('mobile_mir'); >> init.js
echo // Составной хешированный ключ для равномерного распределения >> init.js
echo sh.shardCollection('mobile_mir.products', { category: "hashed", _id: 1 }); >> init.js
echo sh.shardCollection('mobile_mir.orders', { user_id: 'hashed' }); >> init.js
echo sh.shardCollection('mobile_mir.carts', { user_id: 'hashed' }); >> init.js
echo. >> init.js
echo // 5. Создание индексов >> init.js
echo print("Создание индексов..."); >> init.js
echo db.products.createIndex({ category: 1, price: 1 }); >> init.js
echo db.products.createIndex({ name: 1 }); >> init.js
echo db.products.createIndex({ price: 1 }); >> init.js
echo db.orders.createIndex({ user_id: 1, order_date: -1 }); >> init.js
echo db.orders.createIndex({ status: 1, order_date: 1 }); >> init.js
echo db.orders.createIndex({ geo_zone: 1, order_date: -1 }); >> init.js
echo db.carts.createIndex({ user_id: 1, status: 1 }); >> init.js
echo db.carts.createIndex({ session_id: 1, status: 1 }); >> init.js
echo db.carts.createIndex({ expires_at: 1 }, { expireAfterSeconds: 0 }); >> init.js

echo [OK] init.js создан
dir init.js | find "init.js"
echo.

REM ============================================================
REM Этап 2: Запуск инициализации
REM ============================================================
echo Этап 2: Запуск инициализации...
echo.

echo Копирование файла в контейнер...
docker compose cp init.js mongos:/init.js

echo.
echo Запуск инициализации...
echo ============================================================
docker compose exec mongos mongosh --port 27017 /init.js
echo ============================================================
echo.

echo Удаление временного файла...
del init.js
echo.

REM ============================================================
REM Этап 3: Предварительная настройка балансировщика
REM ============================================================
echo Этап 3: Предварительная настройка балансировщика...
echo.

echo Устанавливаем минимальный размер чанка (1MB)...
docker compose exec -T mongos mongosh --port 27017 --quiet --eval "db.getSiblingDB('config').settings.update({ _id: 'chunksize' }, { $set: { value: 1 } }, { upsert: true }); print('Размер чанка установлен на 1MB');" 2>nul
echo.

echo Отключаем балансировку на время вставки данных...
docker compose exec -T mongos mongosh --port 27017 --quiet --eval "sh.stopBalancer(); print('Балансировщик остановлен');" 2>nul
echo.

echo Ждем 3 секунды...
timeout /t 3 /nobreak >nul
echo.

echo ============================================================
echo    ЭТАП 4: ДОБАВЛЕНИЕ ТЕСТОВЫХ ДАННЫХ
echo ============================================================
echo.

REM ============================================================
REM Этап 4: Создание скрипта с данными
REM ============================================================
echo Этап 4: Создание скрипта с тестовыми данными...
echo.

if exist data.js del data.js

echo // Скрипт добавления тестовых данных с перекосом > data.js
echo // =========================================================== >> data.js
echo. >> data.js
echo // Подключение к базе данных >> data.js
echo db = db.getSiblingDB('mobile_mir'); >> data.js
echo. >> data.js
echo // 1. Генерация товаров с перекосом в electronics >> data.js
echo print("Генерация товаров..."); >> data.js
echo var products = []; >> data.js
echo var categories = ['electronics','audio','books','home','sports','toys','clothing','tools']; >> data.js
echo for (var i = 1; i ^<= 1000; i++) { >> data.js
echo   var cat; >> data.js
echo   if (i ^<= 300) { >> data.js
echo     cat = 'electronics'; >> data.js
echo   } else { >> data.js
echo     var remainingCats = categories.filter(c =^> c !== 'electronics'); >> data.js
echo     cat = remainingCats[Math.floor(Math.random() * remainingCats.length)]; >> data.js
echo   } >> data.js
echo   products.push({ >> data.js
echo     name: 'Товар ' + i, >> data.js
echo     category: cat, >> data.js
echo     price: Math.floor(Math.random() * 90000) + 1000, >> data.js
echo     stock: { msk: Math.floor(Math.random() * 100) + 10, spb: Math.floor(Math.random() * 80) + 5 }, >> data.js
echo     description: Array(10000).fill('x').join(''), >> data.js
echo     created_at: new Date(), >> data.js
echo     popularity: Math.floor(Math.random() * 1000) >> data.js
echo   }); >> data.js
echo   if (i %% 100 == 0) { >> data.js
echo     db.products.insertMany(products); >> data.js
echo     products = []; >> data.js
echo     print('Добавлено ' + i + ' товаров'); >> data.js
echo   } >> data.js
echo } >> data.js
echo if (products.length ^> 0) { >> data.js
echo   db.products.insertMany(products); >> data.js
echo } >> data.js
echo. >> data.js
echo // 2. Создание заказов (70%% на electronics) >> data.js
echo print("Создание заказов..."); >> data.js
echo var p = db.products.find().toArray(); >> data.js
echo for (var i = 0; i ^< 200; i++) { >> data.js
echo   var prod; >> data.js
echo   if (Math.random() ^< 0.7) { >> data.js
echo     var electronicsProds = p.filter(item =^> item.category === 'electronics'); >> data.js
echo     prod = electronicsProds[Math.floor(Math.random() * electronicsProds.length)]; >> data.js
echo   } else { >> data.js
echo     prod = p[Math.floor(Math.random() * p.length)]; >> data.js
echo   } >> data.js
echo   db.orders.insertOne({ >> data.js
echo     user_id: 1000 + i, >> data.js
echo     order_date: new Date(Date.now() - Math.random() * 30 * 24 * 60 * 60 * 1000), >> data.js
echo     geo_zone: Math.random() ^> 0.5 ? 'msk' : 'spb', >> data.js
echo     status: ['new','processing','shipped','delivered'][Math.floor(Math.random() * 4)], >> data.js
echo     items: [{ >> data.js
echo       product_id: prod._id, >> data.js
echo       name: prod.name, >> data.js
echo       price: prod.price, >> data.js
echo       quantity: Math.floor(Math.random() * 3) + 1, >> data.js
echo       category: prod.category >> data.js
echo     }], >> data.js
echo     total_amount: prod.price * (Math.floor(Math.random() * 3) + 1) >> data.js
echo   }); >> data.js
echo   if (i %% 50 == 0) { >> data.js
echo     print('Создано ' + i + ' заказов'); >> data.js
echo   } >> data.js
echo } >> data.js
echo print('Заказы созданы'); >> data.js
echo. >> data.js
echo // 3. Создание корзин >> data.js
echo print("Создание корзин..."); >> data.js
echo for (var i = 0; i ^< 50; i++) { >> data.js
echo   var prod = p[Math.floor(Math.random() * p.length)]; >> data.js
echo   db.carts.insertOne({ >> data.js
echo     user_id: Math.random() ^> 0.3 ? 2000 + i : null, >> data.js
echo     session_id: 'sess_' + i, >> data.js
echo     status: Math.random() ^> 0.2 ? 'active' : 'abandoned', >> data.js
echo     items: [{ product_id: prod._id, quantity: Math.floor(Math.random() * 3) + 1 }], >> data.js
echo     created_at: new Date(Date.now() - Math.random() * 7 * 24 * 60 * 60 * 1000), >> data.js
echo     updated_at: new Date(), >> data.js
echo     expires_at: new Date(Date.now() + 7*24*60*60*1000) >> data.js
echo   }); >> data.js
echo   if (i %% 20 == 0) { >> data.js
echo     print('Создано ' + i + ' корзин'); >> data.js
echo   } >> data.js
echo } >> data.js
echo print('Корзины созданы'); >> data.js
echo. >> data.js
echo // 4. Статистика >> data.js
echo print('\n========================================'); >> data.js
echo print('СТАТИСТИКА ПОСЛЕ ДОБАВЛЕНИЯ'); >> data.js
echo print('========================================'); >> data.js
echo var totalProducts = db.products.countDocuments(); >> data.js
echo var totalOrders = db.orders.countDocuments(); >> data.js
echo var totalCarts = db.carts.countDocuments(); >> data.js
echo print('Товаров: ' + totalProducts); >> data.js
echo print('Заказов: ' + totalOrders); >> data.js
echo print('Корзин: ' + totalCarts); >> data.js
echo. >> data.js
echo print('\nРаспределение товаров по категориям:'); >> data.js
echo db.products.aggregate([ >> data.js
echo   { $group: { _id: "$category", count: { $sum: 1 } } }, >> data.js
echo   { $sort: { count: -1 } } >> data.js
echo ]).forEach(stat =^> { >> data.js
echo   print('  ' + stat._id + ': ' + stat.count + ' товаров'); >> data.js
echo }); >> data.js

echo [OK] data.js создан
echo.

REM ============================================================
REM Этап 5: Запуск добавления данных
REM ============================================================
echo Этап 5: Добавление тестовых данных...
echo.

echo Копирование файла в контейнер...
docker compose cp data.js mongos:/data.js

echo.
echo Запуск добавления данных...
echo ============================================================
docker compose exec mongos mongosh --port 27017 /data.js
echo ============================================================
echo.

echo Удаление временного файла...
del data.js
echo.

REM ============================================================
REM Этап 6: Принудительное создание чанков и запуск балансировки
REM ============================================================
echo Этап 6: Принудительное создание чанков и запуск балансировки...
echo.

echo Создаем чанки с помощью splitFind (первая попытка)...
docker compose exec -T mongos mongosh --port 27017 --quiet --eval "try { sh.splitFind('mobile_mir.products', { category: 'electronics', _id: 1 }); print('Чанк создан'); } catch(e) { print('Ошибка: ' + e); }" 2>nul
echo.

echo Включаем балансировщик...
docker compose exec -T mongos mongosh --port 27017 --quiet --eval "sh.startBalancer(); print('Балансировщик запущен');" 2>nul
echo.

echo Ждем 60 секунд для балансировки...
timeout /t 60 /nobreak >nul
echo.

REM ============================================================
REM Этап 7: Создание диагностического скрипта
REM ============================================================
echo Этап 7: Создание диагностического скрипта...
echo.

if exist diagnose.js del diagnose.js

echo // Диагностический скрипт для проверки распределения данных > diagnose.js
echo // =========================================================== >> diagnose.js
echo. >> diagnose.js
echo print('\n========================================'); >> diagnose.js
echo print('ДИАГНОСТИКА РАСПРЕДЕЛЕНИЯ ДАННЫХ ПО ШАРДАМ'); >> diagnose.js
echo print('========================================\n'); >> diagnose.js
echo. >> diagnose.js
echo // 1. Общая информация о кластере >> diagnose.js
echo print('1. СПИСОК ШАРДОВ В КЛАСТЕРЕ:'); >> diagnose.js
echo var shards = db.adminCommand({ listShards: 1 }).shards; >> diagnose.js
echo if (shards) { >> diagnose.js
echo   shards.forEach(function(shard) { >> diagnose.js
echo     print('  ' + shard._id + ': ' + shard.host); >> diagnose.js
echo   }); >> diagnose.js
echo } >> diagnose.js
echo print(''); >> diagnose.js
echo. >> diagnose.js
echo // 2. Статус шардирования баз данных >> diagnose.js
echo print('2. ЗАШАРДИРОВАННЫЕ БАЗЫ ДАННЫХ:'); >> diagnose.js
echo db.getSiblingDB('config').databases.find({ partitioned: true }).forEach(function(db) { >> diagnose.js
echo   print('  ' + db._id + ': primary=' + db.primary); >> diagnose.js
echo }); >> diagnose.js
echo print(''); >> diagnose.js
echo. >> diagnose.js
echo // 3. Зашардированные коллекции >> diagnose.js
echo print('3. ЗАШАРДИРОВАННЫЕ КОЛЛЕКЦИИ:'); >> diagnose.js
echo db.getSiblingDB('config').collections.find().forEach(function(coll) { >> diagnose.js
echo   print('  ' + coll._id + ': ключ ' + JSON.stringify(coll.key)); >> diagnose.js
echo }); >> diagnose.js
echo print(''); >> diagnose.js
echo. >> diagnose.js
echo // 4. Общая статистика по коллекциям >> diagnose.js
echo print('4. ОБЩАЯ СТАТИСТИКА ПО КОЛЛЕКЦИЯМ:'); >> diagnose.js
echo var mobile = db.getSiblingDB('mobile_mir'); >> diagnose.js
echo print('  products: ' + mobile.products.countDocuments() + ' документов'); >> diagnose.js
echo print('  orders: ' + mobile.orders.countDocuments() + ' документов'); >> diagnose.js
echo print('  carts: ' + mobile.carts.countDocuments() + ' документов'); >> diagnose.js
echo print(''); >> diagnose.js
echo. >> diagnose.js
echo // 5. Распределение чанков по шардам >> diagnose.js
echo print('5. РАСПРЕДЕЛЕНИЕ ЧАНКОВ ПО ШАРДАМ:'); >> diagnose.js
echo var config = db.getSiblingDB('config'); >> diagnose.js
echo. >> diagnose.js
echo print('  products:'); >> diagnose.js
echo var productChunks = config.chunks.find({ ns: 'mobile_mir.products' }).toArray(); >> diagnose.js
echo if (productChunks.length == 0) { >> diagnose.js
echo   print('    ⚠️ Нет чанков! Данные не распределяются'); >> diagnose.js
echo } else { >> diagnose.js
echo   var chunkStats = {}; >> diagnose.js
echo   productChunks.forEach(function(chunk) { >> diagnose.js
echo     chunkStats[chunk.shard] = (chunkStats[chunk.shard] || 0) + 1; >> diagnose.js
echo   }); >> diagnose.js
echo   for (var shard in chunkStats) { >> diagnose.js
echo     print('    ' + shard + ': ' + chunkStats[shard] + ' чанков'); >> diagnose.js
echo   } >> diagnose.js
echo } >> diagnose.js
echo. >> diagnose.js
echo // 6. ВАЖНО: Распределение товаров electronics по шардам >> diagnose.js
echo print('\n6. РАСПРЕДЕЛЕНИЕ ТОВАРОВ ИЗ КАТЕГОРИИ ELECTRONICS ПО ШАРДАМ:'); >> diagnose.js
echo. >> diagnose.js
echo var total = mobile.products.countDocuments({ category: 'electronics' }); >> diagnose.js
echo print('  Всего товаров electronics: ' + total); >> diagnose.js
echo print('  Распределение по шардам:'); >> diagnose.js
echo. >> diagnose.js
echo var shardHosts = { >> diagnose.js
echo   rs1: 'shard11:27018', >> diagnose.js
echo   rs2: 'shard21:27018' >> diagnose.js
echo }; >> diagnose.js
echo. >> diagnose.js
echo var counts = []; >> diagnose.js
echo for (var shard in shardHosts) { >> diagnose.js
echo   try { >> diagnose.js
echo     var conn = new Mongo(shardHosts[shard]); >> diagnose.js
echo     var shardDB = conn.getDB('mobile_mir'); >> diagnose.js
echo     var count = shardDB.products.countDocuments({ category: 'electronics' }); >> diagnose.js
echo     var percent = ((count / total) * 100).toFixed(2); >> diagnose.js
echo     print('    ' + shard + ': ' + count + ' товаров (' + percent + '%%)'); >> diagnose.js
echo     if (count ^> 0) counts.push(count); >> diagnose.js
echo     conn.close(); >> diagnose.js
echo   } catch(e) { >> diagnose.js
echo     print('    ' + shard + ': ошибка подключения'); >> diagnose.js
echo   } >> diagnose.js
echo } >> diagnose.js
echo. >> diagnose.js
echo if (counts.length ^> 1) { >> diagnose.js
echo   var max = Math.max.apply(null, counts); >> diagnose.js
echo   var min = Math.min.apply(null, counts); >> diagnose.js
echo   var ratio = (max / min).toFixed(2); >> diagnose.js
echo   print(''); >> diagnose.js
echo   print('  ОЦЕНКА РАСПРЕДЕЛЕНИЯ: Соотношение max/min: ' + ratio); >> diagnose.js
echo   if (ratio ^< 1.5) { >> diagnose.js
echo     print('  ✅ Хорошее распределение'); >> diagnose.js
echo   } else { >> diagnose.js
echo     print('  ❌ Плохое распределение'); >> diagnose.js
echo   } >> diagnose.js
echo } >> diagnose.js
echo. >> diagnose.js
echo // 7. Статус балансировщика >> diagnose.js
echo print('\n7. СТАТУС БАЛАНСИРОВЩИКА:'); >> diagnose.js
echo print('  sh.getBalancerState(): ' + sh.getBalancerState()); >> diagnose.js
echo. >> diagnose.js
echo // 8. Информация о последних перемещениях >> diagnose.js
echo print('\n8. ПОСЛЕДНИЕ ПЕРЕМЕЩЕНИЯ ЧАНКОВ:'); >> diagnose.js
echo var moves = db.getSiblingDB('config').changelog.find({ >> diagnose.js
echo   what: { $in: ['moveChunk.start', 'moveChunk.commit'] }, >> diagnose.js
echo   ns: 'mobile_mir.products' >> diagnose.js
echo }).sort({ time: -1 }).limit(5).toArray(); >> diagnose.js
echo if (moves.length ^> 0) { >> diagnose.js
echo   moves.forEach(function(move) { >> diagnose.js
echo     print('  ' + move.time + ': ' + move.what); >> diagnose.js
echo   }); >> diagnose.js
echo } else { >> diagnose.js
echo   print('  Нет записей о перемещениях'); >> diagnose.js
echo } >> diagnose.js
echo. >> diagnose.js
echo print('\n========================================'); >> diagnose.js
echo print('ДИАГНОСТИКА ЗАВЕРШЕНА'); >> diagnose.js
echo print('========================================'); >> diagnose.js

echo [OK] diagnose.js создан
echo.

REM ============================================================
REM Этап 8: Запуск диагностики
REM ============================================================
echo Этап 8: Запуск диагностики...
echo.

echo Копирование диагностического скрипта...
docker compose cp diagnose.js mongos:/diagnose.js

echo.
echo Запуск диагностики...
echo ============================================================
docker compose exec mongos mongosh --port 27017 /diagnose.js
echo ============================================================
echo.

echo Удаление диагностического скрипта...
del diagnose.js
echo.

REM ============================================================
REM Этап 9: Итоговая информация
REM ============================================================
echo ============================================================
echo    НАСТРОЙКА ЗАВЕРШЕНА
echo ============================================================
echo.
echo КЛЮЧ ШАРДИРОВАНИЯ: { category: 'hashed', _id: 1 }
echo.
echo ПЕРЕКОС В ДАННЫХ: 300 товаров electronics (30%%), 70%% заказов
echo.
echo Для повторной диагностики: docker compose exec mongos mongosh --port 27017 /diagnose.js
echo.
pause
```
# 7. Демонстрация запросов с разными read preference
|Тип запроса	|Read Preference	|Команда	|Ожидаемая задержка|
|:---|:---|:---|:---|
|Поиск товаров	|secondary	db.getMongo().setReadPref('secondary'); db.products.find({ category: "electronics" }).limit(3)	|5-10 сек|
|Проверка остатков	|primary	|db.getMongo().setReadPref('primary'); db.products.findOne({}, { name: 1, stock: 1 })	|< 500 мс|
|История заказов|	secondary	|db.getMongo().setReadPref('secondary'); db.orders.find({ user_id: 1001 }).sort({ order_date: -1 })	|5-10 сек|
|Статус заказа	|primary	|db.getMongo().setReadPref('primary'); db.orders.findOne({ _id: ObjectId("...") }, { status: 1 })	|< 1 сек|
|Корзина пользователя	|primary	|db.getMongo().setReadPref('primary'); db.carts.findOne({ session_id: 'sess_0', status: 'active' })	|< 100 мс|

# 8. Заключение
Предложенный комплекс мер позволяет решить проблему "горячих" шардов:

|Мера	|Описание	|Метрики для контроля	|Эффект|
|:---|:---|:---|:---|
|Мониторинг	|Сбор 20+ метрик нагрузки, распределения данных и системных ресурсов	|Все метрики из раздела 4	|Своевременное выявление дисбаланса|
|Смена ключа шардирования|	Использование составного хешированного ключа { category: "hashed", _id: 1 }	|Распределение electronics по шардам	|Равномерное распределение популярной категории|
|Автоматический перебалансировщик	|Внешний скрипт на Python с анализом метрик и перемещением чанков	|Количество перемещений, время реакции	|Динамическое реагирование на изменения|
|Интеграция с Prometheus	|Экспорт метрик для визуализации в Grafana|Дашборды с графиками	|Наглядный контроль состояния|
|Read Preference	|Использование secondary для не критичных операций	|Время ответа, нагрузка на primary|	Снижение нагрузки на primary на 30-40%|

## Рекомендации по внедрению:
### Этап 1 (День 1): Развернуть мониторинг с описанными метриками, настроить сбор логов

### Этап 2 (День 2): Протестировать новый ключ шардирования на стенде, проверить распределение

### Этап 3 (День 3): Развернуть автоматический перебалансировщик в тестовом режиме

### Этап 4 (День 4): Настроить алерты в Telegram/Slack при превышении порогов

### Этап 5 (День 5): Внедрить в production с постепенным наращиванием нагрузки

### Пример алерта в Telegram:
text
🚨 ALERT: Обнаружен дисбаланс шардов!
Время: 2024-05-24 15:30:00
Тип: hot_category_imbalance
Категория: electronics
Распределение: rs1=250, rs2=50
Соотношение: 5.0 (порог 1.5)
Действие: Запущено автоматическое перемещение чанков
```