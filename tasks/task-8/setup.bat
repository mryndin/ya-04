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