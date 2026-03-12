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
