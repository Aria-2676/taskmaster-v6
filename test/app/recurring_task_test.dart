// 循环任务：模板 + 实例。
//
// 锁三件事：
//   1. 幂等 —— 同一天同一条模板只生成一次（load 会反复调用）
//   2. 命中规则 —— 每周只在同一天、每月要在月底兜底
//   3. 模板不出现在日列表 —— 否则用户会看到两条长得一样的任务

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:v5_app/app/data/task_repository.dart';
import 'package:v5_app/core/data/v6_database.dart';
import 'package:v5_app/app/models/task.dart';
import 'package:v5_app/core/data/v6_plugin_tables.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });

  late Database db;
  late TaskRepository repo;

  setUp(() async {
    db = await V6Database.open(
      path: inMemoryDatabasePath,
      pluginSchema: PluginSchemaRegistry(),
    );
    addTearDown(db.close);
    repo = TaskRepository(db);
  });

  /// 建一条模板（起始日 = start，规则 = rule）。
  Future<int> template(String title, DateTime start, String rule) async {
    final id = await repo.insert(title: title, day: start);
    await repo.setRecurrence(id, rule);
    return id;
  }

  group('每天', () {
    test('当天生成一条实例，带着 loop_id', () async {
      final tid = await template('喝水', DateTime(2026, 12, 1), 'daily');
      final created = await repo.ensureRecurringFor(DateTime(2026, 12, 1));
      expect(created, 1);

      final tasks = await repo.tasksOn(DateTime(2026, 12, 1));
      expect(tasks, hasLength(1));
      expect(tasks.single.title, '喝水');
      // loop_id 由 repository 拼成 task:<模板id>
      expect(await _loopIdOf(db, tasks.single.id), TaskRepository.loopIdOf(tid));
    });

    test('同一天调两次只生成一条', () async {
      await template('喝水', DateTime(2026, 12, 1), 'daily');
      await repo.ensureRecurringFor(DateTime(2026, 12, 1));
      final second = await repo.ensureRecurringFor(DateTime(2026, 12, 1));
      expect(second, 0, reason: '第二次必须幂等');
      expect(await repo.tasksOn(DateTime(2026, 12, 1)), hasLength(1));
    });

    test('起始日之前不生成', () async {
      await template('喝水', DateTime(2026, 12, 10), 'daily');
      expect(await repo.ensureRecurringFor(DateTime(2026, 12, 9)), 0);
    });

    test('隔了几天看，各自生成一条，互不影响', () async {
      await template('喝水', DateTime(2026, 12, 1), 'daily');
      await repo.ensureRecurringFor(DateTime(2026, 12, 1));
      await repo.ensureRecurringFor(DateTime(2026, 12, 5));
      expect(await repo.tasksOn(DateTime(2026, 12, 1)), hasLength(1));
      expect(await repo.tasksOn(DateTime(2026, 12, 5)), hasLength(1));
    });

    test('昨天那条勾掉了，今天照样有新的一条', () async {
      await template('喝水', DateTime(2026, 12, 1), 'daily');
      await repo.ensureRecurringFor(DateTime(2026, 12, 1));
      final yesterday = (await repo.tasksOn(DateTime(2026, 12, 1))).single;
      await repo.setDone(yesterday.id, true);

      await repo.ensureRecurringFor(DateTime(2026, 12, 2));
      final today = await repo.tasksOn(DateTime(2026, 12, 2));
      expect(today, hasLength(1));
      expect(today.single.isDone, isFalse);
    });
  });

  group('每周 / 每月', () {
    test('每周只在同星期几生成', () async {
      // 2026-12-01 是周二
      await template('周会', DateTime(2026, 12, 1), 'weekly');
      expect(await repo.ensureRecurringFor(DateTime(2026, 12, 2)), 0,
          reason: '周三是别的日子');
      expect(await repo.ensureRecurringFor(DateTime(2026, 12, 8)), 1,
          reason: '下周二应该生成');
    });

    test('每月 31 号：小月落在最后一天', () async {
      await template('月底对账', DateTime(2026, 1, 31), 'monthly');
      // 2026-02 只有 28 天
      expect(await repo.ensureRecurringFor(DateTime(2026, 2, 28)), 1);
      expect(await repo.ensureRecurringFor(DateTime(2026, 2, 27)), 0);
      // 4 月只有 30 天
      expect(await repo.ensureRecurringFor(DateTime(2026, 4, 30)), 1);
    });
  });

  group('模板的可见性', () {
    test('日列表里看不到模板，只看到实例', () async {
      await template('喝水', DateTime(2026, 12, 1), 'daily');
      await repo.ensureRecurringFor(DateTime(2026, 12, 1));
      final tasks = await repo.tasksOn(DateTime(2026, 12, 1));
      // 模板本身 cpl_time 也是 12-01，但 recurrence != none，必须被排除
      expect(tasks, hasLength(1), reason: '只剩自动生成的那条');
      expect(tasks.single.title, '喝水');
    });

    test('日历角标不数模板', () async {
      await template('喝水', DateTime(2026, 12, 1), 'daily');
      final counts = await repo.dailyCounts(DateTime(2026, 12, 1), DateTime(2026, 12, 1));
      // 模板被排除，这一格在生成实例前应该是空的
      expect(counts[DateTime(2026, 12, 1)] ?? 0, 0);
    });

    test('逾期列表也不捞模板', () async {
      // 模板起始日在过去、未完成 —— 不排除的话它会天天挂在"逾期"里
      await template('喝水', DateTime(2026, 11, 25), 'daily');
      final overdue = await repo.overdueBefore(DateTime(2026, 12, 1));
      expect(overdue, isEmpty, reason: '模板不是待办，不该算逾期');
    });

    test('全局搜索不返回模板', () async {
      await template('喝水', DateTime(2026, 11, 25), 'daily');
      await repo.ensureRecurringFor(DateTime(2026, 12, 1));
      final hits = await repo.search('喝水');
      expect(hits, hasLength(1), reason: '只该搜到今天的实例，不该把模板也算一条');
      expect(hits.single.isRecurringInstance, isTrue);
    });

    test('recurringTemplates 能列出模板（设置界面要用）', () async {
      await template('喝水', DateTime(2026, 12, 1), 'daily');
      await repo.insert(title: '普通任务', day: DateTime(2026, 12, 1));
      final templates = await repo.recurringTemplates();
      expect(templates.map((t) => t.title), <String>['喝水']);
    });
  });

  group('复制', () {
    test('标题、优先级、标签都跟着实例走', () async {
      await repo.insertTag(const Tag(id: 0, name: '生活'));
      final tagId = (await repo.allTags()).single.id;
      final tid = await repo.insert(
        title: '遛狗',
        day: DateTime(2026, 12, 1),
        priority: 'orange',
        tagIds: <int>[tagId],
      );
      await repo.setRecurrence(tid, 'daily');

      await repo.ensureRecurringFor(DateTime(2026, 12, 3));
      final instance = (await repo.tasksOn(DateTime(2026, 12, 3))).single;
      expect(instance.title, '遛狗');
      expect(instance.priority, 'orange');
      expect(instance.tags.map((t) => t.name), <String>['生活']);
    });
  });
}

/// 直接读 loop_id（Task 模型不暴露它，测试里单独查）。
Future<String?> _loopIdOf(Database db, int taskId) async {
  final rows = await db.query(
    'tasks',
    columns: <String>['loop_id'],
    where: 'id = ?',
    whereArgs: <Object?>[taskId],
  );
  return rows.isEmpty ? null : rows.single['loop_id'] as String?;
}
