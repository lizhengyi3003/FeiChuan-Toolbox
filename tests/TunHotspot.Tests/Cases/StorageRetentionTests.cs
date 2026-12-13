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
            CheckBackups(new ToolboxStore(Path.Combine(root.FullName, "upgrade")), check);
            CheckDiagnostics(Path.Combine(root.FullName, "logs"), check);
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
        string[] Copies() => Directory.GetFiles(store.Root, "before-update-*.db");
        store.Set("source", 1);
        string first = store.CreateUpdateBackup("1.0");
        check(first == new ToolboxStore(store.Root).CreateUpdateBackup("1.0") && Copies().Length == 1,
            "相同数据库内容与组件版本即使重新打开也复用核验备份");
        using (var db = Open(first))
            check(Scalar(db, "SELECT CAST(value AS INTEGER) FROM metadata WHERE key='source'") == 1,
                "升级前恢复点可独立读回原数据");
        string second = store.CreateUpdateBackup("2.0");
        check(first != second && Copies().Length == 2, "不同目标版本独立备份，保留上个恢复点");
        File.SetLastWriteTimeUtc(first, DateTime.UtcNow.AddHours(-1));
        store.Set("source", 2);
        string third = store.CreateUpdateBackup("2.0");
        check(third != second && Copies().Length == 2 && !File.Exists(first) && File.Exists(second),
            "源库变化后建立新恢复点并按数量淘汰最早副本");
        string own = Path.Combine(store.Root, "before-update-local.db");
        File.WriteAllText(own, "not a backup");
        string manual = Path.Combine(Directory.CreateDirectory(Path.Combine(store.Root, "database-backups")).FullName, "toolbox-manual.db");
        File.Copy(second, manual);
        string legacy = Path.Combine(store.Root, $"before-update-20261201-123456-{Guid.NewGuid():N}.db");
        File.Copy(second, legacy);
        store.CreateUpdateBackup("2.0", 1);
        check(File.Exists(third) && !File.Exists(second) && !File.Exists(legacy) && File.Exists(own) && File.Exists(manual),
            "单份超出预算保留最新核验恢复点，旧格式按预算轮转，手动与未知文件不动");
        var before = File.ReadAllBytes(third);
        using (var writer = Open(Path.Combine(store.Root, "toolbox.db")))
        {
            using var tx = writer.BeginTransaction();
            try { store.CreateUpdateBackup("3.0"); throw new Exception("并发写入时不应备份"); }
            catch (IOException) { check(File.Exists(third), "并发写入阻止备份，不删除已有恢复点"); }
        }
        store.Set("schema", "invalid");
        try { store.CreateUpdateBackup("3.0"); throw new Exception("无效备份被提升"); }
        catch (InvalidDataException)
        {
            check(before.SequenceEqual(File.ReadAllBytes(third)) && !Directory.EnumerateFiles(store.Root, "*.partial*").Any() &&
                Copies().Length == 2, "新副本校验失败，临时文件清除，最后恢复点内容逐字节不变");
        }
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
