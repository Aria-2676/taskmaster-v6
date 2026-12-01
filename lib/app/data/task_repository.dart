import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../../core/data/v6_schema.dart';
import '../models/recycled_task.dart';
import '../models/task.dart';

/// v6 的任务仓储。**唯一**直接写 `tasks` / `task_tags` 表的地方。
///
/// 刻意只做四件事：按日取、改完成态、进回收站、批量取标签。
/// 不做货币、不做统计——那些要么是插件的活，要么读别的表。
class TaskRepository {
  TaskRepository(this._db);

  final Database _db;

  /// 优先级排序：红 > 橙 > 黄 > 蓝 > 白。放 SQL 里做，避免全量取回内存再排。
  static const String _priorityRank = '''
    CASE t.${TaskCol.priority}
      WHEN 'red' THEN 1
      WHEN 'orange' THEN 2
      WHEN 'yellow' THEN 3
      WHEN 'blue' THEN 4
      ELSE 5
    END''';

  /// 取某一天的任务。未完成的排前面，其次按优先级，再按创建时间。
  Future<List<Task>> tasksOn(DateTime day) async {
    final rows = await _db.rawQuery('''
      SELECT t.*, (
        SELECT GROUP_CONCAT(${TaskTagCol.tagId})
        FROM ${V6Table.taskTags} tt
        WHERE tt.${TaskTagCol.taskId} = t.${TaskCol.id}
      ) AS tag_ids
      FROM ${V6Table.tasks} t
      WHERE t.${TaskCol.cplTime} = ? AND t.${TaskCol.recurrence} = 'none'
      ORDER BY t.${TaskCol.isOk} ASC, $_priorityRank, t.${TaskCol.createdAt} ASC
    ''', <Object?>[TaskDate.dayKey(day)]);
    return _hydrate(rows);
  }

  /// 取一段日期（含首尾）的任务数，供日历标记/统计类插件使用。
  Future<Map<DateTime, int>> dailyCounts(DateTime from, DateTime to) async {
    final rows = await _db.rawQuery('''
      SELECT ${TaskCol.cplTime} AS d, COUNT(*) AS n
      FROM ${V6Table.tasks}
      WHERE ${TaskCol.cplTime} >= ? AND ${TaskCol.cplTime} <= ?
        AND ${TaskCol.recurrence} = 'none'
      GROUP BY ${TaskCol.cplTime}
    ''', <Object?>[TaskDate.dayKey(from), TaskDate.dayKey(to)]);
    return <DateTime, int>{
      for (final r in rows) TaskDate.parseDay(r['d']! as String): r['n']! as int,
    };
  }

  /// 取一段日期（含首尾）的任务，供插件的数据 API 使用。
  /// **必须带 limit**：不允许插件一次拉全量。
  Future<List<Task>> tasksBetween(DateTime from, DateTime to, {int limit = 200}) async {
    final rows = await _db.rawQuery('''
      SELECT t.*, (
        SELECT GROUP_CONCAT(${TaskTagCol.tagId})
        FROM ${V6Table.taskTags} tt
        WHERE tt.${TaskTagCol.taskId} = t.${TaskCol.id}
      ) AS tag_ids
      FROM ${V6Table.tasks} t
      WHERE t.${TaskCol.cplTime} >= ? AND t.${TaskCol.cplTime} <= ?
        AND t.${TaskCol.recurrence} = 'none'
      ORDER BY t.${TaskCol.cplTime} ASC, $_priorityRank
      LIMIT ?
    ''', <Object?>[TaskDate.dayKey(from), TaskDate.dayKey(to), limit]);
    return _hydrate(rows);
  }

  /// 早于 [before] 且**未完成**的任务（逾期）。
  ///
  /// 逾期任务不该消失：用户不会记得回翻日期，漏掉的会一直漏。
  /// 只取未完成的 —— 昨天做完的不算逾期，那是历史。
  /// 排序按日期**倒序**：昨天的比上个月的更相关。
  Future<List<Task>> overdueBefore(DateTime before, {int limit = 100}) async {
    final rows = await _db.rawQuery('''
      SELECT t.*, (
        SELECT GROUP_CONCAT(${TaskTagCol.tagId})
        FROM ${V6Table.taskTags} tt
        WHERE tt.${TaskTagCol.taskId} = t.${TaskCol.id}
      ) AS tag_ids
      FROM ${V6Table.tasks} t
      WHERE t.${TaskCol.cplTime} < ? AND t.${TaskCol.isOk} = 0
        AND t.${TaskCol.recurrence} = 'none'
      ORDER BY t.${TaskCol.cplTime} DESC, $_priorityRank
      LIMIT ?
    ''', <Object?>[TaskDate.dayKey(before), limit]);
    return _hydrate(rows);
  }

  /// 全局搜索：标题和描述都搜。
  ///
  /// `%` `_` `\` 要转义 —— 用户搜「100%」时，`%` 是 LIKE 的通配符，
  /// 不转义会变成"匹配任何东西"，搜出一堆不相干的任务。
  Future<List<Task>> search(String keyword, {int limit = 50}) async {
    final trimmed = keyword.trim();
    if (trimmed.isEmpty) return const <Task>[];
    final like = '%${_escapeLike(trimmed)}%';
    final rows = await _db.rawQuery('''
      SELECT t.*, (
        SELECT GROUP_CONCAT(${TaskTagCol.tagId})
        FROM ${V6Table.taskTags} tt
        WHERE tt.${TaskTagCol.taskId} = t.${TaskCol.id}
      ) AS tag_ids
      FROM ${V6Table.tasks} t
      WHERE (t.${TaskCol.title} LIKE ? ESCAPE '\\' OR t.${TaskCol.description} LIKE ? ESCAPE '\\')
        AND t.${TaskCol.recurrence} = 'none'
      ORDER BY t.${TaskCol.isOk} ASC, t.${TaskCol.cplTime} DESC, $_priorityRank
      LIMIT ?
    ''', <Object?>[like, like, limit]);
    return _hydrate(rows);
  }

  /// 循环任务的实例前缀。`loop_id` 将来可能被别的功能复用，加前缀免得混淆。
  static const String _loopPrefix = 'task:';

  static String loopIdOf(int templateId) => '$_loopPrefix$templateId';

  /// 实例对应的模板 id。不是实例（普通任务/模板本身）返回 null。
  static int? templateIdFromLoopId(String? loopId) {
    if (loopId == null || !loopId.startsWith(_loopPrefix)) return null;
    return int.tryParse(loopId.substring(_loopPrefix.length));
  }

  /// 给 [day] 补生成所有该出现的循环任务实例，返回新生成的条数。
  ///
  /// 幂等：同一条模板在同一天最多一条（靠 `loop_id + cpl_time` 判断）。
  /// 先一次查出"这天已有的实例"，而不是每个模板查一次 —— 模板可能有几十条，
  /// 逐个查会在每次切日期时都打几十次 SQL。
  /// 生成窗口：往前多少天、往后多少天。
  ///
  /// **没有窗口就是无限生成**：用户每翻一个日期都会触发一次，
  /// 翻半年日历能造出上百条实例；而"每天"这种规则本身没有终点，
  /// 翻到 2030 年也会老老实实生成一条。
  ///
  /// 往前 30 天够用户回看"上周该做什么"；往后 7 天够看到本周剩下几天。
  /// 更远的日期宁可空白，也不要凭空往库里写东西。
  static const int _windowPastDays = 30;
  static const int _windowFutureDays = 7;

  Future<int> ensureRecurringFor(DateTime day, {DateTime? now}) async {
    final key = TaskDate.dayKey(day);
    final day0 = DateTime(day.year, day.month, day.day);

    final today = _startOfToday(now);
    if (day0.isBefore(today.subtract(const Duration(days: _windowPastDays))) ||
        day0.isAfter(today.add(const Duration(days: _windowFutureDays)))) {
      return 0;
    }

    final templates = await _db.query(
      V6Table.tasks,
      where: '${TaskCol.recurrence} != ?',
      whereArgs: <Object?>['none'],
    );
    if (templates.isEmpty) return 0;

    final existingRows = await _db.query(
      V6Table.tasks,
      columns: <String>[TaskCol.loopId],
      where: '${TaskCol.cplTime} = ? AND ${TaskCol.loopId} IS NOT NULL',
      whereArgs: <Object?>[key],
    );
    final existing = existingRows
        .map((r) => r[TaskCol.loopId])
        .whereType<String>()
        .toSet();

    var created = 0;
    await _db.transaction((txn) async {
      for (final row in templates) {
        final templateId = row[TaskCol.id] as int;
        final rule = row[TaskCol.recurrence] as String? ?? 'none';
        final start = TaskDate.parseDay(row[TaskCol.cplTime] as String);
        final untilRaw = row[TaskCol.recurrenceUntil] as String?;
        final until = (untilRaw == null || untilRaw.isEmpty)
            ? null
            : TaskDate.parseDay(untilRaw);
        if (!_matchesRule(rule, start, day0, until: until)) continue;

        final loopId = loopIdOf(templateId);
        if (existing.contains(loopId)) continue;

        final newId = await txn.insert(V6Table.tasks, <String, Object?>{
          TaskCol.title: row[TaskCol.title],
          TaskCol.description: row[TaskCol.description],
          TaskCol.isWord: row[TaskCol.isWord] ?? 0,
          TaskCol.isOk: 0,
          TaskCol.cplTime: key,
          TaskCol.recurrence: 'none',
          TaskCol.loopId: loopId,
          TaskCol.estimatedMinutes: row[TaskCol.estimatedMinutes],
          TaskCol.priority: row[TaskCol.priority] ?? 'white',
          TaskCol.createdAt: TaskDate.timeKey(DateTime.now()),
        });

        // 标签也跟着复制，否则"每周读一章"这种带标签的任务会一天天掉标签
        final tagRows = await txn.query(
          V6Table.taskTags,
          columns: <String>[TaskTagCol.tagId],
          where: '${TaskTagCol.taskId} = ?',
          whereArgs: <Object?>[templateId],
        );
        for (final tagRow in tagRows) {
          await txn.insert(V6Table.taskTags, <String, Object?>{
            TaskTagCol.taskId: newId,
            TaskTagCol.tagId: tagRow[TaskTagCol.tagId],
          });
        }
        existing.add(loopId);
        created++;
      }
    });
    if (created > 0) {
      debugPrint('[loop] $key 生成了 $created 条循环任务实例');
    }
    return created;
  }

  /// [now] 只给测试用：不注入的话所有窗口判断都锚死在真实今天上，
  /// 就没办法测"下个月那天"会不会生成。
  static DateTime _startOfToday([DateTime? now]) {
    final base = now ?? DateTime.now();
    return DateTime(base.year, base.month, base.day);
  }

  /// 这条规则在 [day] 是否命中。[start] 是起始日（只取年月日），
  /// [until] 是截止日（含当天，空 = 一直重复）。
  static bool _matchesRule(
    String rule,
    DateTime start,
    DateTime day, {
    DateTime? until,
  }) {
    final from = DateTime(start.year, start.month, start.day);
    if (day.isBefore(from)) return false;
    if (until != null && day.isAfter(DateTime(until.year, until.month, until.day))) {
      return false;
    }
    switch (rule) {
      case 'daily':
        return true;
      case 'weekly':
        return day.weekday == from.weekday;
      case 'monthly':
        // 起始日是 31 号、当月只有 30 天时落在最后一天。
        // 不做这一步的话，"每月 31 号"在 2/4/6/9/11 月永远不出现。
        final lastDay = DateTime(day.year, day.month + 1, 0).day;
        final target = from.day > lastDay ? lastDay : from.day;
        return day.day == target;
      default:
        return false;
    }
  }

  /// 改循环规则（`none` = 取消循环，这条任务变回普通任务）。
  Future<void> setRecurrence(int id, String rule, {String? until}) async {
    await _db.update(
      V6Table.tasks,
      <String, Object?>{
        TaskCol.recurrence: rule,
        // 取消循环时顺手清掉截止日：留着它下次再开循环会莫名"只重复到某天"
        TaskCol.recurrenceUntil: rule == 'none' ? null : until,
      },
      where: '${TaskCol.id} = ?',
      whereArgs: <Object?>[id],
    );
  }

  /// 按 id 取单条任务（含标签）。找不到返回 null。
  Future<Task?> taskById(int id) async {
    final rows = await _db.rawQuery('''
      SELECT t.*, (
        SELECT GROUP_CONCAT(${TaskTagCol.tagId})
        FROM ${V6Table.taskTags} tt
        WHERE tt.${TaskTagCol.taskId} = t.${TaskCol.id}
      ) AS tag_ids
      FROM ${V6Table.tasks} t
      WHERE t.${TaskCol.id} = ?
      LIMIT 1
    ''', <Object?>[id]);
    if (rows.isEmpty) return null;
    final tasks = await _hydrate(rows);
    return tasks.isEmpty ? null : tasks.single;
  }

  /// 所有循环任务的模板（不按日期，专供设置界面）。
  Future<List<Task>> recurringTemplates() async {
    final rows = await _db.query(
      V6Table.tasks,
      where: '${TaskCol.recurrence} != ?',
      whereArgs: <Object?>['none'],
      orderBy: '${TaskCol.createdAt} ASC',
    );
    return rows.map((r) => Task.fromRow(r)).toList();
  }

  /// 所有设了提醒的任务（含已过点的，交给调用方判断）。
  ///
  /// 启动重排要用**全量**而不是当天视图：用户今天设了明天的提醒，
  /// 今天重启 App 时如果只排当天，明天那条就悄悄消失了。
  Future<List<Task>> withReminders() async {
    final rows = await _db.rawQuery('''
      SELECT t.*, (
        SELECT GROUP_CONCAT(${TaskTagCol.tagId})
        FROM ${V6Table.taskTags} tt
        WHERE tt.${TaskTagCol.taskId} = t.${TaskCol.id}
      ) AS tag_ids
      FROM ${V6Table.tasks} t
      WHERE t.${TaskCol.remindAt} IS NOT NULL AND t.${TaskCol.remindAt} != ''
        AND t.${TaskCol.recurrence} = 'none'
      ORDER BY t.${TaskCol.remindAt} ASC
      LIMIT 200
    ''');
    return _hydrate(rows);
  }

  String _escapeLike(String raw) => raw
      .replaceAll('\\', '\\\\')
      .replaceAll('%', '\\%')
      .replaceAll('_', '\\_');

  Future<List<Tag>> allTags() async {    final rows = await _db.query(V6Table.tags, orderBy: TagCol.id);
    return rows
        .map((r) => Tag(
              id: r[TagCol.id]! as int,
              name: r[TagCol.name] as String? ?? '',
              color: r[TagCol.color] as String? ?? '#2196F3',
            ))
        .toList();
  }

  Future<int> insert({
    required String title,
    required DateTime day,
    String? description,
    String priority = 'white',
    int? estimatedMinutes,
    String? remindAt,
    List<int> tagIds = const <int>[],
  }) async {
    return _db.transaction<int>((txn) async {
      final now = DateTime.now();
      final id = await txn.insert(V6Table.tasks, <String, Object?>{
        TaskCol.title: title,
        TaskCol.description: description,
        TaskCol.remindAt: remindAt,
        TaskCol.cplTime: TaskDate.dayKey(day),
        TaskCol.priority: priority,
        TaskCol.isOk: 0,
        TaskCol.isWord: 0,
        TaskCol.recurrence: 'none',
        TaskCol.estimatedMinutes: estimatedMinutes,
        TaskCol.createdAt: TaskDate.timeKey(now),
      });
      for (final tagId in tagIds) {
        await txn.insert(
          V6Table.taskTags,
          <String, Object?>{TaskTagCol.taskId: id, TaskTagCol.tagId: tagId},
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      return id;
    });
  }

  /// 全量更新一个任务，并**替换**它的标签关联。
  ///
  /// 标签用"先删后插"而不是做差集：任务上的标签通常只有几个，
  /// 差集要读一次、比一次、再算增删，代码更多而收益为零。
  Future<void> update(
    int id, {
    required String title,
    String? description,
    required DateTime day,
    required String priority,
    int? estimatedMinutes,
    String? remindAt,
    List<int> tagIds = const <int>[],
  }) async {
    await _db.transaction((txn) async {
      await txn.update(
        V6Table.tasks,
        <String, Object?>{
          TaskCol.title: title,
          TaskCol.description: description,
          TaskCol.cplTime: TaskDate.dayKey(day),
          TaskCol.priority: priority,
          TaskCol.remindAt: remindAt,
          TaskCol.estimatedMinutes: estimatedMinutes,
        },
        where: '${TaskCol.id} = ?',
        whereArgs: <Object?>[id],
      );

      await txn.delete(
        V6Table.taskTags,
        where: '${TaskTagCol.taskId} = ?',
        whereArgs: <Object?>[id],
      );
      for (final tagId in tagIds) {
        await txn.insert(
          V6Table.taskTags,
          <String, Object?>{TaskTagCol.taskId: id, TaskTagCol.tagId: tagId},
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
    });
  }

  Future<void> setDone(int id, bool done) async {
    await _db.update(
      V6Table.tasks,
      <String, Object?>{
        TaskCol.isOk: done ? 1 : 0,
        TaskCol.completedAt: done ? TaskDate.timeKey(DateTime.now()) : null,
      },
      where: '${TaskCol.id} = ?',
      whereArgs: <Object?>[id],
    );
  }

  /// 部分更新。**给插件写接口用**：插件只交它想改的那几项，
  /// 没提到的列一律不动（和 [update] 的"全量覆盖"是两件事）。
  ///
  /// [fields] 的 key 必须来自 [TaskCol] 常量，值已经过校验 —— 这里不猜类型，
  /// 拼 SQL 用的是这些 key，所以上层绝不能直接塞外部字符串进来。
  /// [tagIds] 为 null 表示"不动标签"，空列表表示"清空标签"。
  ///
  /// 返回 false 表示没有这条任务（插件拿了个过期的 id）。
  Future<bool> patch(
    int id,
    Map<String, Object?> fields, {
    List<int>? tagIds,
  }) async {
    if (fields.isEmpty && tagIds == null) return false;
    return _db.transaction<bool>((txn) async {
      final exists = await txn.query(
        V6Table.tasks,
        columns: <String>[TaskCol.id],
        where: '${TaskCol.id} = ?',
        whereArgs: <Object?>[id],
        limit: 1,
      );
      if (exists.isEmpty) return false;

      if (fields.isNotEmpty) {
        await txn.update(
          V6Table.tasks,
          fields,
          where: '${TaskCol.id} = ?',
          whereArgs: <Object?>[id],
        );
      }
      if (tagIds != null) {
        await txn.delete(
          V6Table.taskTags,
          where: '${TaskTagCol.taskId} = ?',
          whereArgs: <Object?>[id],
        );
        for (final tagId in tagIds) {
          await txn.insert(
            V6Table.taskTags,
            <String, Object?>{TaskTagCol.taskId: id, TaskTagCol.tagId: tagId},
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
      }
      return true;
    });
  }

  /// 某条任务是否存在（插件的 update 前先判一下，好回 not_found 而不是静默失败）
  Future<bool> exists(int id) async {
    final rows = await _db.query(
      V6Table.tasks,
      columns: <String>[TaskCol.id],
      where: '${TaskCol.id} = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// 单条任务（带标签）。钩子发事件时要用它的完整信息，
  /// 否则订阅方（货币插件）拿不到估时，算不出该给多少。
  Future<Task?> findById(int id) async {
    final rows = await _db.rawQuery('''
      SELECT t.*, (
        SELECT GROUP_CONCAT(${TaskTagCol.tagId})
        FROM ${V6Table.taskTags} tt
        WHERE tt.${TaskTagCol.taskId} = t.${TaskCol.id}
      ) AS tag_ids
      FROM ${V6Table.tasks} t
      WHERE t.${TaskCol.id} = ?
      LIMIT 1
    ''', <Object?>[id]);
    final list = await _hydrate(rows);
    return list.isEmpty ? null : list.first;
  }
  /// 删除任务。
  ///
  /// [toRecycle] 为 true 时整行拷进 `recycled_tasks`（可恢复），
  /// 为 false 时**直接物理删除**（`task_tags` 靠外键级联清掉）。
  /// 默认值故意不设成"进回收站"——由调用方按用户开关显式传入，
  /// 免得哪天忘了传就悄悄留下垃圾。
  Future<void> delete(int id, {required bool toRecycle}) async {
    if (!toRecycle) {
      await _db.delete(
        V6Table.tasks,
        where: '${TaskCol.id} = ?',
        whereArgs: <Object?>[id],
      );
      return;
    }
    await moveToRecycle(id);
  }

  /// 进回收站：整行拷到 `recycled_tasks`，再删原行（`task_tags` 靠外键级联清理）。
  Future<void> moveToRecycle(int id) async {
    await _db.transaction((txn) async {
      final rows = await txn.query(
        V6Table.tasks,
        where: '${TaskCol.id} = ?',
        whereArgs: <Object?>[id],
        limit: 1,
      );
      if (rows.isEmpty) return;

      // 先把标签 id 记下来：删任务时 `task_tags` 会被外键级联清掉，
      // 不在这里存快照，恢复出来的任务就永远是"裸"的。
      final tagRows = await txn.query(
        V6Table.taskTags,
        columns: <String>[TaskTagCol.tagId],
        where: '${TaskTagCol.taskId} = ?',
        whereArgs: <Object?>[id],
      );
      final tagIds = tagRows
          .map((r) => r[TaskTagCol.tagId])
          .whereType<int>()
          .toList()
        ..sort();

      final row = Map<String, Object?>.of(rows.first)
        ..remove(TaskCol.id)
        ..[RecycledTaskCol.taskId] = id
        ..[RecycledTaskCol.deletedAt] = TaskDate.timeKey(DateTime.now())
        ..[RecycledTaskCol.tagIds] = tagIds.isEmpty ? null : tagIds.join(',');
      // 删模板时把**未来还没发生**的实例一并清掉。
      //
      // 不清理的话，用户"删掉每天喝水"之后，明天那条实例还会自己冒出来 ——
      // 因为它是之前就生成好的，不依赖模板还活着。用户会以为删不掉。
      // 历史实例保留：那是"我那天做过什么"的记录，不该跟着规则一起消失。
      final recurrence = row[TaskCol.recurrence] as String? ?? 'none';
      if (recurrence != 'none') {
        final todayKey = TaskDate.dayKey(DateTime.now());
        await txn.delete(
          V6Table.tasks,
          where: '${TaskCol.loopId} = ? AND ${TaskCol.cplTime} > ? AND ${TaskCol.isOk} = 0',
          whereArgs: <Object?>[loopIdOf(id), todayKey],
        );
      }

      await txn.insert(V6Table.recycledTasks, row);
      await txn.delete(V6Table.tasks, where: '${TaskCol.id} = ?', whereArgs: <Object?>[id]);
    });
  }

  /// 回收站列表，最近删除的在前
  Future<List<RecycledTask>> recycledTasks({int limit = 200}) async {
    final rows = await _db.query(
      V6Table.recycledTasks,
      orderBy: '${RecycledTaskCol.deletedAt} DESC',
      limit: limit,
    );
    return rows.map(RecycledTask.fromRow).toList();
  }

  Future<int> recycledCount() async {
    final rows =
        await _db.rawQuery('SELECT COUNT(*) AS n FROM ${V6Table.recycledTasks}');
    return rows.first['n']! as int;
  }

  /// 从回收站恢复：拷回 `tasks`（**拿新 id**，原 id 已被自增序列让给别人），
  /// 成功后再删回收站那行。
  ///
  /// 标签会一起恢复：删除时把 tag id 存进了 `recycled_tasks.tag_ids`。
  /// 唯一会丢的情况是那个标签在这期间被删掉了 —— 外键不允许指向不存在的标签，
  /// 所以只能跳过它，而不是让整条恢复失败。
  Future<void> restoreFromRecycle(int recycledId) async {
    await _db.transaction((txn) async {
      final rows = await txn.query(
        V6Table.recycledTasks,
        where: '${RecycledTaskCol.id} = ?',
        whereArgs: <Object?>[recycledId],
        limit: 1,
      );
      if (rows.isEmpty) return;

      final snapshot = rows.first;
      final restored = Map<String, Object?>.of(snapshot)
        ..remove(RecycledTaskCol.id)
        ..remove(RecycledTaskCol.taskId)
        ..remove(RecycledTaskCol.deletedAt)
        ..remove(RecycledTaskCol.tagIds);

      final newTaskId = await txn.insert(V6Table.tasks, restored);

      // 重建标签关联。**只重建仍然存在的标签**：标签可能在这期间被删了，
      // 直接插会让外键拒绝整条事务，用户看到的是"恢复失败"。
      final raw = snapshot[RecycledTaskCol.tagIds] as String?;
      if (raw != null && raw.isNotEmpty) {
        for (final tagId in raw.split(',').map(int.tryParse).whereType<int>()) {
          final exists = await txn.query(
            V6Table.tags,
            columns: <String>[TagCol.id],
            where: '${TagCol.id} = ?',
            whereArgs: <Object?>[tagId],
            limit: 1,
          );
          if (exists.isEmpty) continue;
          await txn.insert(
            V6Table.taskTags,
            <String, Object?>{TaskTagCol.taskId: newTaskId, TaskTagCol.tagId: tagId},
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
      }

      await txn.delete(
        V6Table.recycledTasks,
        where: '${RecycledTaskCol.id} = ?',
        whereArgs: <Object?>[recycledId],
      );
    });
  }

  /// 永久删除回收站里的单条
  Future<void> purgeRecycled(int recycledId) async {
    await _db.delete(
      V6Table.recycledTasks,
      where: '${RecycledTaskCol.id} = ?',
      whereArgs: <Object?>[recycledId],
    );
  }

  /// 清空回收站
  Future<void> purgeAllRecycled() async {
    await _db.delete(V6Table.recycledTasks);
  }

  /// 统计超过 [age] 的回收站条目数。
  /// 用于"把保留时长改短"之前的确认 —— 得先知道会删掉几条，
  /// 否则确认框只能说一句空话。
  Future<int> countRecycleOlderThan(Duration age) async {
    final cutoff = TaskDate.timeKey(DateTime.now().subtract(age));
    final rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n FROM ${V6Table.recycledTasks} '
      'WHERE ${RecycledTaskCol.deletedAt} < ?',
      <Object?>[cutoff],
    );
    return rows.first['n']! as int;
  }

  /// 清理超过 [age] 的回收站记录，返回删掉的行数。
  ///
  /// 没有后台服务：在每次打开 app 时扫一遍即可 —— 这是本地离线应用，
  /// 用户不开 app 的时间段里"过期数据还留着"没有任何影响。
  Future<int> purgeRecycleOlderThan(Duration age) async {
    final cutoff = TaskDate.timeKey(DateTime.now().subtract(age));
    return _db.delete(
      V6Table.recycledTasks,
      where: '${RecycledTaskCol.deletedAt} < ?',
      whereArgs: <Object?>[cutoff],
    );
  }

  Future<int> countTasks() async {
    final rows = await _db.rawQuery('SELECT COUNT(*) AS n FROM ${V6Table.tasks}');
    return rows.first['n']! as int;
  }

  Future<void> insertTag(Tag tag) async {
    await _db.insert(
      V6Table.tags,
      <String, Object?>{
        TagCol.name: tag.name,
        TagCol.color: tag.color,
        TagCol.createdAt: TaskDate.timeKey(DateTime.now()),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  Future<void> renameTag(int id, String name) async {
    await _db.update(
      V6Table.tags,
      <String, Object?>{TagCol.name: name},
      where: '${TagCol.id} = ?',
      whereArgs: <Object?>[id],
    );
  }

  Future<void> setTagColor(int id, String color) async {
    await _db.update(
      V6Table.tags,
      <String, Object?>{TagCol.color: color},
      where: '${TagCol.id} = ?',
      whereArgs: <Object?>[id],
    );
  }

  /// 删标签。`task_tags` 靠外键 CASCADE 自动清掉，**任务本身不受影响**。
  Future<void> deleteTag(int id) async {
    await _db.delete(V6Table.tags, where: '${TagCol.id} = ?', whereArgs: <Object?>[id]);
  }

  /// 每个标签被多少个任务使用（标签管理页显示"3 个任务"用）。
  ///
  /// 只统计 `tasks` 里的：回收站里的任务不算"正在用"，
  /// 否则删标签时那句"N 个任务在用"会把人吓住。
  Future<Map<int, int>> tagUsage() async {
    final rows = await _db.rawQuery('''
      SELECT tt.${TaskTagCol.tagId} AS id, COUNT(*) AS n
      FROM ${V6Table.taskTags} tt
      JOIN ${V6Table.tasks} t ON t.${TaskCol.id} = tt.${TaskTagCol.taskId}
      GROUP BY tt.${TaskTagCol.tagId}
    ''');
    return <int, int>{
      for (final r in rows) r['id']! as int: r['n']! as int,
    };
  }

  /// 批量取标签，避免每个任务都查一次（N+1）。
  Future<List<Task>> _hydrate(List<Map<String, Object?>> rows) async {
    if (rows.isEmpty) return const <Task>[];
    final tags = await allTags();
    final byId = <int, Tag>{for (final t in tags) t.id: t};

    return rows.map((row) {
      final raw = row['tag_ids'] as String?;
      final ids = raw == null
          ? const <int>[]
          : raw.split(',').map(int.tryParse).whereType<int>().toList();
      return Task.fromRow(
        row,
        tags: ids.map((i) => byId[i]).whereType<Tag>().toList(),
      );
    }).toList();
  }
}
