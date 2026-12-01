import 'package:flutter/material.dart';

import '../../core/data/v6_schema.dart';

/// v6 的任务模型。**不含任何货币字段**——`reward_points` / `is_deducted` 已随货币插件移出主包。
///
/// 日期约定（与 [V6Table.tasks] 的表结构对应）：
/// - `dueDate` 对应 `cpl_time`，**只到天**，以 `yyyy-MM-dd` 存储（按日期查任务走索引）
/// - `createdAt` / `completedAt` 是完整时间戳
class Task {
  const Task({
    required this.id,
    required this.title,
    required this.dueDate,
    required this.priority,
    required this.isDone,
    this.description,
    this.estimatedMinutes,
    this.createdAt,
    this.completedAt,
    this.remindAt,
    this.recurrence = Recurrence.none,
    this.recurrenceUntil,
    this.loopId,
    this.tags = const <Tag>[],
  });

  factory Task.fromRow(Map<String, Object?> row, {List<Tag> tags = const <Tag>[]}) {
    return Task(
      id: row[TaskCol.id]! as int,
      title: row[TaskCol.title] as String? ?? '',
      description: row[TaskCol.description] as String?,
      dueDate: TaskDate.parseDay(row[TaskCol.cplTime] as String),
      priority: row[TaskCol.priority] as String? ?? 'white',
      isDone: (row[TaskCol.isOk] as int? ?? 0) != 0,
      estimatedMinutes: row[TaskCol.estimatedMinutes] as int?,
      createdAt: TaskDate.parseTime(row[TaskCol.createdAt] as String?),
      completedAt: TaskDate.parseTime(row[TaskCol.completedAt] as String?),
      remindAt: row[TaskCol.remindAt] as String?,
      recurrence: row[TaskCol.recurrence] as String? ?? Recurrence.none,
      recurrenceUntil: row[TaskCol.recurrenceUntil] as String?,
      loopId: row[TaskCol.loopId] as String?,
      tags: tags,
    );
  }

  final int id;
  final String title;

  /// 提醒时间，`yyyy-MM-dd HH:mm`。null = 不提醒。
  ///
  /// 存字符串而不是 DateTime：它是"用户设定的墙上时间"，
  /// 序列化进 SQLite 时不该被时区来回换算（换算一次就少一小时那种 bug 见多了）。
  final String? remindAt;

  /// 循环规则：`none` / `daily` / `weekly` / `monthly`。
  /// 不是 `none` 的就是**模板**（不出现在日列表，由它生成实例）。
  final String recurrence;

  /// 重复截止日（`yyyy-MM-dd`，含当天）。空 = 一直重复。
  final String? recurrenceUntil;

  /// 实例指回模板（`task:<模板id>`）；普通任务和模板本身为空。
  final String? loopId;

  /// 这条是不是自动生成的循环实例。
  bool get isRecurringInstance => loopId != null;
  final String? description;

  /// 属于哪一天（本地日期，零点）
  final DateTime dueDate;

  /// red / orange / yellow / blue / white
  final String priority;

  final bool isDone;

  /// 预计工时（分钟）。主包只存不解释，计价归货币插件
  final int? estimatedMinutes;

  final DateTime? createdAt;
  final DateTime? completedAt;

  final List<Tag> tags;

  Task copyWith({bool? isDone, DateTime? completedAt}) => Task(
        id: id,
        title: title,
        description: description,
        dueDate: dueDate,
        priority: priority,
        isDone: isDone ?? this.isDone,
        estimatedMinutes: estimatedMinutes,
        createdAt: createdAt,
        completedAt: completedAt ?? this.completedAt,
        tags: tags,
      );

  Color get priorityColor => switch (priority) {
        'red' => const Color(0xFFE53935),
        'orange' => const Color(0xFFFB8C00),
        'yellow' => const Color(0xFFFDD835),
        'blue' => const Color(0xFF1E88E5),
        _ => const Color(0xFFBDBDBD),
      };

  /// 事件钩子的负载。
  ///
  /// 只放**订阅方能算出结果**的字段：估时、优先级、标签都在里面，
  /// 货币插件据此结算就不必再回查一次库（也就不会读到"已经变了"的版本）。
  /// 不放描述：那是用户写给自己的，插件没有理由看到。
  Map<String, Object?> toHookPayload() => <String, Object?>{
        'taskId': id,
        'title': title,
        'dueDate': TaskDate.dayKey(dueDate),
        'priority': priority,
        'estimatedMinutes': estimatedMinutes,
        'tags': <String>[for (final tag in tags) tag.name],
      };
}

class Tag {
  const Tag({required this.id, required this.name, this.color = '#2196F3'});

  final int id;
  final String name;

  /// `#RRGGBB`
  final String color;

  Color get displayColor {
    final hex = color.replaceFirst('#', '');
    final value = int.tryParse(hex, radix: 16);
    if (value == null) return const Color(0xFF2196F3);
    return Color(0xFF000000 | value);
  }
}

/// 日期格式化/解析的**唯一入口**。
///
/// 存字符串而不是毫秒时间戳，是为了让 `WHERE cpl_time = ?` 能直接命中索引，
/// 也让 `sqlite3` 命令行里看到的是人眼可读的日期。
class TaskDate {
  const TaskDate._();

  /// `2026-10-22`（本地日期，不带时区）
  static String dayKey(DateTime d) {
    final y = d.year.toString().padLeft(4, '0');
    final m = d.month.toString().padLeft(2, '0');
    final day = d.day.toString().padLeft(2, '0');
    return '$y-$m-$day';
  }

  static DateTime parseDay(String s) {
    final parts = s.split('-');
    if (parts.length != 3) return DateTime.now();
    return DateTime(
      int.tryParse(parts[0]) ?? 1970,
      int.tryParse(parts[1]) ?? 1,
      int.tryParse(parts[2]) ?? 1,
    );
  }

  /// 完整时间戳（UTC 存储，读取时转本地）
  static String timeKey(DateTime d) => d.toUtc().toIso8601String();

  static DateTime? parseTime(String? s) =>
      s == null ? null : DateTime.tryParse(s)?.toLocal();
}

/// 循环规则的取值。
///
/// 用常量类而不是 enum：**值会落到数据库里**，enum 改名或重排会悄悄破坏存量数据。
/// 这几个字符串在 `docs/plugin-contract.md` 里给插件看的是同一套。
class Recurrence {
  const Recurrence._();

  static const String none = 'none';
  static const String daily = 'daily';
  static const String weekly = 'weekly';
  static const String monthly = 'monthly';

  static const List<String> values = <String>[none, daily, weekly, monthly];

  static String label(String rule) => switch (rule) {
        daily => '每天',
        weekly => '每周',
        monthly => '每月',
        _ => '不重复',
      };
}
