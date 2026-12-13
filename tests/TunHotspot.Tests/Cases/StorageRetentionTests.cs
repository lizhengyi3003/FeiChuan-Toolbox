using Microsoft.Data.Sqlite;
using TunHotspot.Core;

internal static class StorageRetentionTests
{
    public static async Task Run(Action<bool, string> check)
    {
        var root = Directory.CreateTempSubdirectory("TunHotspot-retention-");
        try
        {
            var store = new ToolboxStore(Path.Combine(root.FullName, "events"));
            CheckEvents(store, check);
            await CheckScheduling(store, check);
            await CheckEventWriter(Path.Combine(root.FullName, "writer"), check);
            await CheckGapRecovery(Path.Combine(root.FullName, "recovery"), check);
            CheckBackups(new ToolboxStore(Path.Combine(root.FullName, "upgrade")), check);
            CheckUpgradeEntry(Path.Combine(root.FullName, "upgrade-entry"), check);
            CheckDiagnostics(Path.Combine(root.FullName, "logs"), check);
            CheckAutomaticRotation(Path.Combine(root.FullName, "auto-rotate"), check);
        }
        finally { root.Delete(true); }
    }

    private static SqliteConnection Open(string path)
    {
        var db = new SqliteConnection(new SqliteConnectionStringBuilder
            { DataSource = path, Mode = SqliteOpenMode.ReadWrite, Pooling = false }.ToString());
        db.Open();
        return db;
    }

    private static long Scalar(SqliteConnection db, string sql)
    {
        using var cmd = db.CreateCommand();
        cmd.CommandText = sql;
        return (long)cmd.ExecuteScalar()!;
    }

    private static void CheckEvents(ToolboxStore store, Action<bool, string> check)
    {
        using var db = Open(Path.Combine(store.Root, "toolbox.db"));
        using var cmd = db.CreateCommand();
        cmd.CommandText = """
            INSERT INTO events VALUES('a','2020','中文');
            INSERT INTO events VALUES('b','2021','测试');
            INSERT INTO alerts VALUES('protected','{}');
            INSERT INTO control_history VALUES('protected','{}');
            INSERT INTO decision_history VALUES('protected','entry','2020','{}');
            """;
        cmd.ExecuteNonQuery();
        check(Scalar(db, "SELECT bytes FROM event_usage") == 12 &&
            Scalar(db, "SELECT SUM(length(data)) FROM events") == 4, "中文事件按 12 字节计量，非 4 个字符");
        store.AddEvents([new() { Detail = "oversized" }], 6);
        check(Scalar(db, "SELECT COUNT(*) FROM events WHERE id='b'") == 1 &&
            Scalar(db, "SELECT bytes FROM event_usage") == 6, "写入跳过超大单条并仅移除最旧事件");
        store.Maintain();
        check(Scalar(db, "SELECT bytes FROM event_usage") == 0 && Scalar(db,
            "SELECT (SELECT count(*) FROM alerts)+(SELECT count(*) FROM control_history)+(SELECT count(*) FROM decision_history)") == 3,
            "七天过期清理保留告警、控制和决策历史");
        // Simulate an existing v1 database, before its first byte-accounting migration.
        cmd.CommandText = """
            DROP TRIGGER event_bytes_insert;
            DROP TRIGGER event_bytes_update;
            DROP TRIGGER event_bytes_delete;
            DROP TABLE event_usage;
            WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i<10000)
            INSERT INTO events SELECT printf('%05d',i),$time, printf('%0*d',10+i%100,i) FROM seq;
            """;
        cmd.Parameters.AddWithValue("$time", DateTimeOffset.UtcNow.AddMinutes(-1).ToString("O"));
        cmd.ExecuteNonQuery();
        const long budget = 2500;
        long oldRemaining = Scalar(db, "SELECT SUM(octet_length(data)) FROM events WHERE rowid > 2500");
        check(oldRemaining > budget, $"旧算法删四分之一后仍剩 {oldRemaining} 字节，超出测试预算");
        store = new ToolboxStore(store.Root);
        var newest = new ObservedEvent { Id = "newest", Detail = "最新" };
        store.AddEvents([newest, newest], budget);
        check(Scalar(db, "SELECT pending_through FROM event_usage") > 0, "首次写入仅迁移有限行数");
        store = new ToolboxStore(store.Root);
        store.MaintainEvents(budget, default);
        long actual = Scalar(db, "SELECT SUM(octet_length(data)) FROM events");
        check(actual <= budget && actual == Scalar(db, "SELECT bytes FROM event_usage") &&
            Scalar(db, "SELECT pending_through FROM event_usage") == 0,
            $"中断续算后 10000 条异构事件清理至 {actual} / {budget} 字节，计数与独立汇总一致");
        check(Scalar(db, "SELECT COUNT(*) FROM events WHERE id IN ('10000','newest')") == 2 &&
            Scalar(db, "SELECT MAX(rowid)-MIN(rowid)+1-COUNT(*) FROM events") == 0,
            "保留最新连续后缀，相同时间按插入顺序稳定淘汰");
        store.AddEvents([newest], budget);
        check(Scalar(db, "SELECT bytes FROM event_usage") == actual, "重复事件不增加计量值");
        store.AddEvents(Enumerable.Range(0, 750).Select(i => new ObservedEvent
            { Id = $"new-{i}", Detail = new string('x', 1 + i % 500) }), budget);
        check(Scalar(db, "SELECT bytes FROM event_usage") <= budget &&
            Scalar(db, "SELECT SUM(octet_length(data)) FROM events") == Scalar(db, "SELECT bytes FROM event_usage") &&
            store.Events(20).Any(x => x.Id == "new-749"), "正常高频多批写入即收敛，不依赖小时维护");
        store.AddEvents([new() { Detail = new string('x', 5000) }], budget);
        check(store.Events().Any(x => x.Id == "new-749") && store.Get<string>("eventRetention")!.Contains("超限事件 1"),
            "超大单条不挤掉最新有效事件且有丢弃提示");
    }

    private static void CheckBackups(ToolboxStore store, Action<bool, string> check)
    {
        Directory.CreateDirectory(Path.Combine(store.Root, "diagnostics"));
        string[] Copies() => Directory.GetFiles(store.Root, "before-update-*.db");
        store.Set("source", 1);
        string first = ToolboxStore.PrepareComponentUpdate(store.Root, "1.0");
        check(first == ToolboxStore.PrepareComponentUpdate(store.Root, "1.0") && Copies().Length == 1,
            "相同数据库内容与组件版本复用核验备份");
        using (var db = Open(first))
            check(Scalar(db, "SELECT CAST(value AS INTEGER) FROM metadata WHERE key='source'") == 1,
                "升级前恢复点可独立读回原数据");
        string second = ToolboxStore.PrepareComponentUpdate(store.Root, "2.0");
        check(first != second && Copies().Length == 2, "不同目标版本独立备份，保留上个恢复点");
        File.SetLastWriteTimeUtc(first, DateTime.UtcNow.AddHours(-1));
        store.Set("source", 2);
        string third = ToolboxStore.PrepareComponentUpdate(store.Root, "2.0");
        check(third != second && Copies().Length == 2 && !File.Exists(first) && File.Exists(second),
            "源库变化后建立新恢复点并按数量淘汰最早副本");
        string own = Path.Combine(store.Root, "before-update-local.db");
        File.WriteAllText(own, "not a backup");
        string manual = Path.Combine(Directory.CreateDirectory(Path.Combine(store.Root, "database-backups")).FullName, "toolbox-manual.db");
        File.Copy(second, manual);
        string legacy = Path.Combine(store.Root, $"before-update-20261201-123456-{Guid.NewGuid():N}.db");
        File.Copy(second, legacy);
        string foreign = Path.Combine(store.Root, $"before-update-20261202-123456-{Guid.NewGuid():N}.db");
        using (var db = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = foreign, Pooling = false }.ToString()))
        {
            db.Open();
            using var create = db.CreateCommand();
            create.CommandText = """
                CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT);
                INSERT INTO metadata VALUES('schema','"1"');
                CREATE TABLE unrelated(contents TEXT);
                """;
            create.ExecuteNonQuery();
        }
        byte[] foreignContents = File.ReadAllBytes(foreign);
        ToolboxStore.PrepareComponentUpdate(store.Root, "2.0", 1);
        check(File.Exists(third) && !File.Exists(second) && File.Exists(legacy) && File.Exists(own) && File.Exists(manual),
            "单份超出预算保留最新核验恢复点，未记录归属的旧格式保留，手动与未知文件不动");
        check(foreignContents.SequenceEqual(File.ReadAllBytes(foreign)) &&
            new DiagnosticLog(store.Root).Recent().Any(x => x.Details.Contains("无法清理 2 份") && x.Details.Contains("超出预算")),
            "同名同版本外来库逐字节保留，未清理数量及预算超额可见");
        var before = File.ReadAllBytes(third);
        using (var writer = Open(Path.Combine(store.Root, "toolbox.db")))
        {
            using var tx = writer.BeginTransaction();
            try { ToolboxStore.PrepareComponentUpdate(store.Root, "3.0"); throw new Exception("并发写入时不应备份"); }
            catch (IOException) { check(File.Exists(third), "并发写入阻止备份，不删除已有恢复点"); }
        }
        store.Set("schema", "invalid");
        try { ToolboxStore.PrepareComponentUpdate(store.Root, "3.0"); throw new Exception("无效备份被提升"); }
        catch (InvalidDataException)
        {
            check(before.SequenceEqual(File.ReadAllBytes(third)) && !Directory.EnumerateFiles(store.Root, "*.partial*").Any() &&
                Copies().Length == 4, "源数据库身份检查失败，未创建临时文件，最后恢复点内容逐字节不变");
        }
    }

    private static void CheckUpgradeEntry(string root, Action<bool, string> check)
    {
        _ = new ToolboxStore(root);
        string dbPath = Path.Combine(root, "toolbox.db");
        using (var db = Open(dbPath))
        using (var sql = db.CreateCommand())
        {
            sql.CommandText = """
                DROP TRIGGER event_bytes_insert;
                DROP TRIGGER event_bytes_update;
                DROP TRIGGER event_bytes_delete;
                DROP TABLE event_usage;
                INSERT INTO events VALUES('legacy','2020','original');
                INSERT INTO control_history VALUES('original-control','original');
                """;
            sql.ExecuteNonQuery();
        }
        var original = File.ReadAllBytes(dbPath);
        try
        {
            ToolboxStore.PrepareComponentUpdate(root, "2.0", 1L << 30, availableBytes: 0);
            throw new Exception("未在迁移前检查空间");
        }
        catch (IOException ex) when (ex.Message.Contains("可用空间不足"))
        {
            check(original.SequenceEqual(File.ReadAllBytes(dbPath)) &&
                !Directory.EnumerateFiles(root, "before-update-*").Any(), "安装入口在低空间时逐字节保留旧库，不执行迁移");
        }
        string backup = ToolboxStore.PrepareComponentUpdate(root, "2.0");
        check(original.SequenceEqual(File.ReadAllBytes(backup)) && original.SequenceEqual(File.ReadAllBytes(dbPath)),
            "安装入口建立的恢复点与初始化之前的旧库字节一致");
        _ = new ToolboxStore(root, true);
        using (var migrated = Open(dbPath))
            check(Scalar(migrated, "SELECT count(*) FROM event_usage") == 1, "完成恢复点后才允许服务初始化迁移");
        // Simulate reverting the migrated database in this isolated fixture only.
        File.Copy(backup, dbPath, overwrite: true);
        bool unchanged = original.SequenceEqual(File.ReadAllBytes(dbPath));
        using var rollback = Open(dbPath);
        check(unchanged &&
            Scalar(rollback, "SELECT count(*) FROM sqlite_schema WHERE name='event_usage'") == 0 &&
            Scalar(rollback, "SELECT count(*) FROM events WHERE id='legacy'") == 1 &&
            Scalar(rollback, "SELECT count(*) FROM control_history WHERE id='original-control'") == 1,
            "回退副本可重新打开，恢复旧结构、原始事件与控制历史");
    }

    private static void CheckDiagnostics(string root, Action<bool, string> check)
    {
        var log = new DiagnosticLog(root);
        Directory.CreateDirectory(log.Folder);
        var incident = log.Record("模拟错误", new IOException("password=fixture-secret"));
        string keep = Path.Combine(log.Folder, "20260101-010101-abcdef012345.json");
        File.WriteAllText(keep, "{}");
        var nested = Directory.CreateDirectory(Path.Combine(log.Folder, "nested"));
        File.WriteAllText(Path.Combine(nested.FullName, "unchanged.json"), "{}");
        var batch = Enumerable.Range(0, 12).Select(i => log.Event("应用", "信息", $"消息 {i}", new string('x', 500))).ToList();
        var current = batch[^1];
        DiagnosticLog.Rotate(log.Folder, current.LogPath, 4, 100000);
        check(batch.Count(x => File.Exists(x.LogPath)) == 3 && File.Exists(current.LogPath) && File.Exists(incident.LogPath),
            "诊断数量预算优先保留当前消息和近期错误");
        long bytes = new FileInfo(current.LogPath).Length + new FileInfo(incident.LogPath).Length;
        DiagnosticLog.Rotate(log.Folder, current.LogPath, 20, bytes);
        check(batch.Count(x => File.Exists(x.LogPath)) == 1 && File.Exists(current.LogPath) && File.Exists(incident.LogPath),
            $"诊断按实际文件大小轮转至 {bytes} 字节");
        check(File.Exists(keep) && nested.GetFiles().Length == 1 && !File.ReadAllText(incident.LogPath).Contains("fixture-secret"),
            "保留同名格式的外来 JSON，不递归处理子目录，错误内容仍脱敏");

        string link = Path.Combine(root, "linked-folder");
        try { Directory.CreateSymbolicLink(link, log.Folder); }
        catch (Exception ex) when (ex is UnauthorizedAccessException or IOException)
        {
            Console.WriteLine("SKIP 无创建符号链接权限，未尝试提权：" + ex.GetType().Name);
            return;
        }
        try
        {
            try { DiagnosticLog.Rotate(link, current.LogPath, 1, 1); throw new Exception("未阻止重解析目录"); }
            catch (IOException) { check(File.Exists(incident.LogPath), "拒绝通过重解析目录轮转日志"); }
        }
        finally { Directory.Delete(link); }
    }

    private static void CheckAutomaticRotation(string root, Action<bool, string> check)
    {
        var log = new DiagnosticLog(root, maxFiles: 2, maxBytes: 100000);
        Directory.CreateDirectory(log.Folder);
        var oldest = log.Event("应用", "信息", "token=old-fixture", code: "api_key=code-fixture");
        var next = log.Event("应用", "信息", "second");
        var saved = File.ReadAllText(oldest.LogPath);
        check(!saved.Contains("old-fixture") && !saved.Contains("code-fixture") &&
            oldest.Operation.Contains("[REDACTED]") && oldest.Code.Contains("[REDACTED]"), "日志操作名和代码均在落盘前脱敏");
        using (var locked = File.Open(oldest.LogPath, FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            var current = log.Record("password=record-fixture", new IOException("synthetic"));
            check(File.Exists(oldest.LogPath) && !File.Exists(next.LogPath) && File.Exists(current.LogPath) &&
                current.StorageWarning.Contains("受阻 1 份") && !File.ReadAllText(current.LogPath).Contains("record-fixture"),
                "自动写入遇到最旧文件无法删除时跳过它，继续淘汰可删除记录");
            using var other = File.Open(current.LogPath, FileMode.Open, FileAccess.Read, FileShare.Read);
            var extra = log.Event("应用", "信息", "last");
            check(extra.StorageWarning.Contains("受阻 2 份") && extra.StorageWarning.Contains("超出轮转目标 1 份") &&
                log.Recent().Single(x => x.Id == extra.Id).StorageWarning == extra.StorageWarning,
                "多个文件阻止删除时仍保存当前消息并持久报告失败和超额");
        }
        var recovered = log.Event("应用", "信息", "after-unlock");
        check(recovered.StorageWarning == "" && Directory.GetFiles(log.Folder, "*.json").Length == 2 &&
            !File.Exists(oldest.LogPath), "锁释放后的下一次写入自动恢复轮转");

        string fallback = log.FallbackFolder;
        if (Directory.Exists(fallback)) throw new IOException("备用日志测试目录已存在");
        Directory.CreateDirectory(fallback);
        try
        {
            var backup = new DiagnosticRecord { Operation = "token=legacy-fixture", Code = "secret=legacy-fixture" };
            backup.LogPath = Path.Combine(fallback, $"{backup.Time:yyyyMMdd-HHmmss}-{backup.Id}.json");
            File.WriteAllText(backup.LogPath, Contract.Encode(backup));
            using var unavailable = File.Open(recovered.LogPath, FileMode.Open, FileAccess.Read, FileShare.None);
            var read = log.Recent();
            check(read.All(x => x.Id != recovered.Id) && read.Any(x => x.Id == backup.Id &&
                !x.Operation.Contains("legacy-fixture") && !x.Code.Contains("legacy-fixture")),
                "主日志文件不可读时仍读取备用记录，历史操作和代码仅在显示时脱敏");
        }
        finally { Directory.Delete(fallback, true); }
    }

    public static async Task RunMonitorChecks(Action<bool, string> check)
    {
        var root = Directory.CreateTempSubdirectory("TunHotspot-monitor-");
        try
        {
            CheckEvents(new ToolboxStore(Path.Combine(root.FullName, "events")), check);
            await CheckGapRecovery(Path.Combine(root.FullName, "recovery"), check);
            await CheckEventWriter(Path.Combine(root.FullName, "writer"), check);
        }
        finally { root.Delete(true); }
    }

    private static async Task CheckProducerExit(Action<bool, string> check)
    {
        string eventId = Guid.NewGuid().ToString("N");
        string root = Path.Combine(Path.GetTempPath(), "TunHotspot-gap-" + eventId);
        if (Directory.Exists(root)) throw new IOException("测试目录已存在。");
        Directory.CreateDirectory(root);
        try
        {
            _ = new ToolboxStore(root);
            var start = new System.Diagnostics.ProcessStartInfo(Environment.ProcessPath!)
            {
                UseShellExecute = false, CreateNoWindow = true
            };
            if (Path.GetFileNameWithoutExtension(start.FileName).Equals("dotnet", StringComparison.OrdinalIgnoreCase))
                start.ArgumentList.Add(typeof(StorageRetentionTests).Assembly.Location);
            start.ArgumentList.Add("--monitor-gap-commit");
            start.ArgumentList.Add(eventId);
            using var child = System.Diagnostics.Process.Start(start) ?? throw new IOException("无法启动隔离测试。");
            await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(30));
            var reopened = new ToolboxStore(root, verifyIntegrity: true);
            using var db = Open(Path.Combine(root, "toolbox.db"));
            check(child.ExitCode == 42 && reopened.Events().Single().Id == eventId && reopened.Alerts.Count == 0 &&
                Scalar(db, "SELECT COUNT(*) FROM monitor_gap_outbox") == 1,
                "独立写入进程在事件提交后退出，重开可见唯一事件及一条待写告警");
            using var writer = new LiveMonitor(reopened, "fixture");
            writer.StartEventWriter();
            await writer.StopAsync().WaitAsync(TimeSpan.FromSeconds(10));
            check(reopened.Alerts is [{ Count: 1, Actual: "restart" }] && reopened.Events().Single().Id == eventId &&
                Scalar(db, "SELECT COUNT(*) FROM monitor_gap_outbox") == 0,
                "独立进程退出后由下一写入者自动完成告警，不重不漏");
        }
        finally { Directory.Delete(root, true); }
    }

    private static async Task CheckGapRecovery(string root, Action<bool, string> check)
    {
        await CheckProducerExit(check);
        Directory.CreateDirectory(Path.Combine(root, "diagnostics"));
        string path = Path.Combine(root, "toolbox.db");
        var store = new ToolboxStore(root);
        void Execute(string sql)
        {
            using var db = Open(path);
            using var cmd = db.CreateCommand();
            cmd.CommandText = sql;
            cmd.ExecuteNonQuery();
        }
        long Pending()
        {
            using var db = Open(path);
            return Scalar(db, "SELECT COUNT(*) FROM monitor_gap_outbox");
        }
        static ObservedEvent Gap() => new() { Kind = "监测缺口", Name = "fixture", Detail = "restart" };
        async Task Restart()
        {
            store = new ToolboxStore(root, verifyIntegrity: true);
            using var monitor = new LiveMonitor(store, "fixture");
            monitor.StartEventWriter();
            await monitor.StopAsync().WaitAsync(TimeSpan.FromSeconds(12));
            check(monitor.State == "已停止", "重开临时数据库并排空遗留待写项，无需新事件");
        }
        var gap = Gap();
        Execute("""
            CREATE TRIGGER fail_enqueue BEFORE INSERT ON monitor_gap_outbox
            BEGIN SELECT RAISE(ABORT,'synthetic enqueue failure'); END;
            """);
        try { store.AddMonitorEvents([gap]); throw new Exception("待写入队失败未中止事务"); }
        catch (SqliteException ex) when (ex.SqliteErrorCode == 19)
        {
            check(store.Events().Count == 0 && store.Alerts.Count == 0 && Pending() == 0,
                "事件插入后待写记录失败，整个事务撤回");
        }
        Execute("DROP TRIGGER fail_enqueue");
        // End the producer's lifetime after the first commit, before any alert operation.
        store.AddMonitorEvents([gap, gap]);
        check(store.Events().Single().Id == gap.Id && Pending() == 1 && store.Alerts.Count == 0,
            "同一事件只提交一次，事件和待写告警同时落盘");
        await Restart();
        check(store.Events().Single().Id == gap.Id && store.Alerts is [{ Count: 1 }] && Pending() == 0,
            "在两次事务间中断，重开后事件和告警各一条");
        store.AddMonitorEvents([gap]);
        await Restart();
        check(store.Events().Count == 1 && store.Alerts is [{ Count: 1 }] && Pending() == 0,
            "重复投递及再次重启不会重复累加");

        var later = Gap();
        store.AddMonitorEvents([later]);
        Execute("""
            CREATE TRIGGER fail_ack BEFORE DELETE ON monitor_gap_outbox
            BEGIN SELECT RAISE(ABORT,'synthetic acknowledgement failure'); END;
            """);
        try { store.FlushMonitorGaps(); throw new Exception("确认失败未中止事务"); }
        catch (SqliteException ex) when (ex.SqliteErrorCode == 19)
        {
            check(store.Alerts is [{ Count: 1 }] && Pending() == 1 && store.Events().Count == 2,
                "告警累加后确认失败，计数回滚且待写记录仍在");
        }
        Execute("DROP TRIGGER fail_ack");
        await Restart();
        check(store.Alerts is [{ Count: 2 }] && Pending() == 0 && store.Events().Count == 2,
            "确认失败后重开，两个不同事件仅累计两次");
        store.AddEvents([Gap()]);
        check(Pending() == 0 && store.Alerts is [{ Count: 2 }], "普通同步入口不重复派生本地告警");

        var expired = Gap();
        expired.Time = DateTimeOffset.UtcNow.AddDays(-10);
        store.AddMonitorEvents([expired]);
        store.MaintainEvents(ToolboxStore.EventCapacityBytes, default);
        check(store.Events().All(x => x.Id != expired.Id) && Pending() == 1, "事件过期不删除尚未处理的告警");
        await Restart();
        check(store.Alerts is [{ Count: 3 }] && Pending() == 0, "独立待写记录在事件过期后仍可恢复");
        var full = Enumerable.Range(0, ToolboxStore.EventBatchLimit).Select(_ => Gap()).ToArray();
        store.AddMonitorEvents(full);
        try { new ToolboxStore(root).AddMonitorEvents([Gap()]); throw new Exception("共享队列超限"); }
        catch (IOException)
        {
            check(Pending() == ToolboxStore.EventBatchLimit && store.Events().Count == 3 + full.Length,
                "共享待写记录限一批，第二写者超出上限时不留下孤立事件");
        }
        await Task.WhenAll(Task.Run(() => new ToolboxStore(root).FlushMonitorGaps()),
            Task.Run(() => new ToolboxStore(root).FlushMonitorGaps()));
        check(Pending() == 0 && store.Alerts.Single().Count == 3 + full.Length,
            "两个恢复者并发消费同一批，告警不重不漏");
    }

    private static async Task CheckEventWriter(string root, Action<bool, string> check)
    {
        Directory.CreateDirectory(Path.Combine(root, "diagnostics"));
        var store = new ToolboxStore(root);
        var log = new DiagnosticLog(root);
        using var db = Open(Path.Combine(store.Root, "toolbox.db"));
        using var command = db.CreateCommand();
        async Task Until(Func<bool> condition)
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(12));
            while (!condition()) await Task.Delay(50, timeout.Token);
        }
        command.CommandText = """
            CREATE TRIGGER block_second BEFORE INSERT ON alerts
            WHEN json_extract(NEW.data,'$.actual')='late'
            BEGIN SELECT RAISE(ABORT,'synthetic alert failure'); END;
            """;
        command.ExecuteNonQuery();
        using (var monitor = new LiveMonitor(store, "fixture"))
        {
            monitor.Enqueue(new() { Kind = "监测缺口", Name = "fixture", Detail = "first" });
            monitor.Enqueue(new() { Kind = "监测缺口", Name = "fixture", Detail = "late" });
            monitor.StartEventWriter();
            await Until(() => log.Recent().Any(x => x.Operation == "监测缺口告警保存暂时受阻"));
            check(store.Events().Count == 2 && store.Alerts is [{ Actual: "first", Count: 1 }],
                "真实写入循环连续三次告警失败后保留待写项，不丢弃先前事件");
            command.CommandText = "DROP TRIGGER block_second";
            command.ExecuteNonQuery();
            await Until(() => store.Alerts.Count == 2);
            await monitor.StopAsync().WaitAsync(TimeSpan.FromSeconds(5));
            check(store.Alerts.All(x => x.Count == 1) && store.Alerts.Any(x => x.Actual == "late") &&
                monitor.State == "已停止", "数据库恢复后无需额外事件即可重试，已保存告警不重复累加");
        }
        command.CommandText = """
            CREATE TRIGGER block_events BEFORE INSERT ON events
            BEGIN SELECT RAISE(ABORT,'synthetic event failure'); END;
            """;
        command.ExecuteNonQuery();
        using (var monitor = new LiveMonitor(store, "fixture"))
        {
            monitor.Enqueue(new() { Kind = "监测缺口", Name = "fixture", Detail = "count-only" });
            monitor.StartEventWriter();
            await Until(() => log.Recent().Any(x => x.Operation == "运行事件保存暂时受阻"));
            monitor.Enqueue(new() { Kind = "监测缺口", Name = "fixture", Detail = "queued" });
            monitor.Enqueue(new() { Kind = "other", Name = "fixture" });
            await monitor.StopAsync().WaitAsync(TimeSpan.FromSeconds(5));
            var record = log.Recent().Single(x => x.Operation == "停止监测时的未保存记录");
            check(record.Details.Contains("事件 3 条") && record.Details.Contains("告警 2 条") &&
                !record.Details.Contains("count-only") && monitor.State.Contains(record.Details),
                "停机保存失败时汇总当前批次和排队事件，仅持久化遗漏数");
        }
        command.CommandText = "DROP TRIGGER block_events";
        command.ExecuteNonQuery();
        command.CommandText = """
            CREATE TRIGGER block_alert BEFORE INSERT ON alerts
            BEGIN SELECT RAISE(ABORT,'synthetic permanent failure'); END;
            """;
        command.ExecuteNonQuery();
        using (var monitor = new LiveMonitor(store, "fixture"))
        {
            monitor.Enqueue(new() { Kind = "监测缺口", Name = "fixture", Detail = "unavailable" });
            monitor.StartEventWriter();
            await Until(() => log.Recent().Count(x => x.Operation == "监测缺口告警保存暂时受阻") == 2);
            await monitor.StopAsync().WaitAsync(TimeSpan.FromSeconds(5));
            check(monitor.State.Contains("下次启动时重试") && !monitor.State.Contains("未保存事件") &&
                Scalar(db, "SELECT COUNT(*) FROM monitor_gap_outbox") == 1 &&
                log.Recent().Any(x => x.Operation == "停止监测时的待写告警" && monitor.State.Contains(x.Details)),
                "告警暂不可写时保留持久待写项，停机提示重试且不误报丢失");
        }
        command.CommandText = "DROP TRIGGER block_alert";
        command.ExecuteNonQuery();
        using (var monitor = new LiveMonitor(store, "fixture"))
        {
            for (int i = 0; i < 305; i++) monitor.Enqueue(new() { Kind = "other" });
            monitor.StartEventWriter();
            await monitor.StopAsync().WaitAsync(TimeSpan.FromSeconds(5));
            check(store.Events().Count == 308 && monitor.State == "已停止", "正常停机排空超过单批容量的事件");
            check(store.Alerts.Single(x => x.Actual == "unavailable").Count == 1 &&
                Scalar(db, "SELECT COUNT(*) FROM monitor_gap_outbox") == 0, "重启后恢复停机时未能处理的告警");
        }
    }

    private static async Task CheckScheduling(ToolboxStore store, Action<bool, string> check)
    {
        using var db = Open(Path.Combine(store.Root, "toolbox.db"));
        using var blocker = db.BeginTransaction();
        using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(12));
        var waits = new List<TimeSpan>();
        var failures = new List<Exception>();
        int calls = 0;
        await LiveMonitor.RunPeriodic(() =>
        {
            calls++;
            if (calls == 1) throw new IOException("synthetic scan failure");
            store.MaintainEvents(2500, stop.Token);
            return Task.CompletedTask;
        }, TimeSpan.FromHours(1), failures.Add, stop.Token, (delay, _) =>
        {
            waits.Add(delay);
            if (calls == 2) blocker.Rollback();
            if (calls >= 3) stop.Cancel();
            return Task.CompletedTask;
        });
        check(failures is [IOException, SqliteException { SqliteErrorCode: 5 or 6 }] && calls == 3,
            "首轮立即执行，扫描异常与真实 SQLite 写锁均未终止后续维护");
        check(waits.SequenceEqual(new[] { TimeSpan.FromSeconds(5), TimeSpan.FromSeconds(10), TimeSpan.FromHours(1) }),
            "失败退避，成功后恢复小时调度");
        using var cancel = new CancellationTokenSource();
        int errors = 0;
        var waiting = LiveMonitor.RunPeriodic(() => Task.CompletedTask, TimeSpan.FromHours(1), _ => errors++, cancel.Token);
        cancel.Cancel();
        await waiting.WaitAsync(TimeSpan.FromSeconds(2));
        try { store.MaintainEvents(2500, cancel.Token); throw new Exception("取消失效"); }
        catch (OperationCanceledException) { check(errors == 0, "取消打断定时等待并阻止新一轮数据库写入"); }
    }
}
