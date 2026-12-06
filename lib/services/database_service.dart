/// SQLite database service for local storage
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';
import '../models/conversation.dart';

/// One pending change for the NAS: the item's latest state is read when sending.
class OutboxEntry {
  final String entity; // conversation | memory | task
  final String entityId;
  final int seq;
  final bool deleted;
  const OutboxEntry(this.entity, this.entityId, this.seq, this.deleted);
}

class DatabaseService {
  static Database? _database;
  static const String _dbName = 'omi_local.db';
  static const int _dbVersion = 5; // 4: NAS sync outbox + triggers; 5: conversation_ai

  /// Tests point this at a temp file or inMemoryDatabasePath.
  @visibleForTesting
  static String? pathOverride;

  /// Called after any write to a synced table (SyncService schedules a sync).
  static VoidCallback? onChange;

  static Future<Database> get database async {
    if (_database != null) return _database!;
    _database = await _initDatabase();
    return _database!;
  }

  @visibleForTesting
  static Future<void> close() async {
    await _database?.close();
    _database = null;
  }

  /// table name → entity type the NAS understands
  static const Map<String, String> syncedTables = {
    'conversations': 'conversation',
    'memories': 'memory',
    'tasks': 'task',
  };

  /// Every insert, update or delete on a synced table records the item in
  /// sync_outbox with a fresh number from a counter that only goes up. One row
  /// per item, so ten edits before the next sync send once. Triggers catch
  /// every write path, including ones added later.
  /// (INSERT OR REPLACE fires only the INSERT trigger: recursive_triggers is off.)
  static Future<void> _createSyncTables(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_counter (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        value INTEGER NOT NULL
      )
    ''');
    await db.execute('INSERT OR IGNORE INTO sync_counter (id, value) VALUES (1, 0)');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_outbox (
        entity TEXT NOT NULL,
        entity_id TEXT NOT NULL,
        seq INTEGER NOT NULL,
        deleted INTEGER NOT NULL,
        PRIMARY KEY (entity, entity_id)
      )
    ''');
    for (final e in syncedTables.entries) {
      final table = e.key;
      final entity = e.value;
      for (final (event, row, deleted) in [('INSERT', 'NEW', 0), ('UPDATE', 'NEW', 0), ('DELETE', 'OLD', 1)]) {
        await db.execute('''
          CREATE TRIGGER IF NOT EXISTS sync_${table}_${event.toLowerCase()}
          AFTER $event ON $table
          BEGIN
            UPDATE sync_counter SET value = value + 1 WHERE id = 1;
            INSERT OR REPLACE INTO sync_outbox (entity, entity_id, seq, deleted)
              VALUES ('$entity', $row.id, (SELECT value FROM sync_counter WHERE id = 1), $deleted);
          END
        ''');
      }
    }
  }

  /// Queue everything that existed before sync was added, oldest first.
  static Future<void> _backfillOutbox(DatabaseExecutor db) async {
    for (final e in syncedTables.entries) {
      final rows = await db.query(e.key, columns: ['id'], orderBy: 'created_at ASC');
      for (final row in rows) {
        await db.execute('UPDATE sync_counter SET value = value + 1 WHERE id = 1');
        await db.execute(
          'INSERT OR REPLACE INTO sync_outbox (entity, entity_id, seq, deleted) '
          'VALUES (?, ?, (SELECT value FROM sync_counter WHERE id = 1), 0)',
          [e.value, row['id']],
        );
      }
    }
  }

  /// LLM summaries pulled from the NAS. Not a synced table (no triggers), so
  /// saving one never sends anything back.
  static Future<void> _createAiTable(DatabaseExecutor db) async {
    await db.execute(
        'CREATE TABLE IF NOT EXISTS conversation_ai (id TEXT PRIMARY KEY, enriched_at TEXT NOT NULL, data TEXT NOT NULL)');
  }

  static Future<Database> _initDatabase() async {
    final path = pathOverride ?? join(await getDatabasesPath(), _dbName);

    return await openDatabase(
      path,
      version: _dbVersion,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE conversations (
            id TEXT PRIMARY KEY,
            created_at INTEGER NOT NULL,
            title TEXT,
            summary TEXT,
            transcript TEXT
          )
        ''');
        
        await db.execute('''
          CREATE TABLE chat_messages (
            id TEXT PRIMARY KEY,
            conversation_id TEXT,
            text TEXT NOT NULL,
            is_user INTEGER NOT NULL,
            created_at INTEGER NOT NULL
          )
        ''');
        
        await db.execute('''
          CREATE TABLE memories (
            id TEXT PRIMARY KEY,
            content TEXT NOT NULL,
            category TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            source_conversation_id TEXT
          )
        ''');
        
        await db.execute('''
          CREATE TABLE tasks (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            description TEXT,
            due_date INTEGER,
            created_at INTEGER NOT NULL,
            source_conversation_id TEXT,
            is_completed INTEGER NOT NULL DEFAULT 0
          )
        ''');
        await _createSyncTables(db);
        await _createAiTable(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS memories (
              id TEXT PRIMARY KEY,
              content TEXT NOT NULL,
              category TEXT NOT NULL,
              created_at INTEGER NOT NULL,
              source_conversation_id TEXT
            )
          ''');
        }
        if (oldVersion < 3) {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS tasks (
              id TEXT PRIMARY KEY,
              title TEXT NOT NULL,
              description TEXT,
              due_date INTEGER,
              created_at INTEGER NOT NULL,
              source_conversation_id TEXT,
              is_completed INTEGER NOT NULL DEFAULT 0
            )
          ''');
        }
        if (oldVersion < 4) {
          await _createSyncTables(db);
          await _backfillOutbox(db);
        }
        if (oldVersion < 5) await _createAiTable(db);
      },
    );
  }

  // === NAS sync outbox ===

  /// Oldest changes first.
  static Future<List<OutboxEntry>> pendingSync({int limit = 100}) async {
    final db = await database;
    final rows = await db.query('sync_outbox', orderBy: 'seq ASC', limit: limit);
    return rows
        .map((r) => OutboxEntry(
              r['entity'] as String,
              r['entity_id'] as String,
              r['seq'] as int,
              (r['deleted'] as int) == 1,
            ))
        .toList();
  }

  static Future<int> pendingSyncCount() async {
    final db = await database;
    return Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM sync_outbox')) ?? 0;
  }

  /// Clears entries the NAS has accepted. The `seq <= ?` guard keeps any
  /// change made while the upload was in flight queued for the next sync.
  static Future<void> ackSync(List<OutboxEntry> sent) async {
    if (sent.isEmpty) return;
    final db = await database;
    final batch = db.batch();
    for (final e in sent) {
      batch.delete(
        'sync_outbox',
        where: 'entity = ? AND entity_id = ? AND seq <= ?',
        whereArgs: [e.entity, e.entityId, e.seq],
      );
    }
    await batch.commit(noResult: true);
  }

  /// The item's current state in the shape the NAS expects, or null if the row
  /// is gone (then it is sent as a delete).
  static Future<Map<String, dynamic>?> syncRecord(String entity, String id) async {
    final db = await database;
    final table = syncedTables.entries.firstWhere((e) => e.value == entity).key;
    final rows = await db.query(table, where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    final r = rows.first;
    switch (entity) {
      case 'conversation':
        List<dynamic> segments = const [];
        final raw = r['transcript'] as String?;
        if (raw != null && raw.isNotEmpty) {
          try {
            segments = jsonDecode(raw) as List<dynamic>;
          } catch (_) {}
        }
        return {
          'id': r['id'],
          'created_at': r['created_at'],
          'title': r['title'],
          'summary': r['summary'],
          'segments': segments,
        };
      case 'memory':
        return {
          'id': r['id'],
          'content': r['content'],
          'category': r['category'],
          'created_at': r['created_at'],
          'source_conversation_id': r['source_conversation_id'],
        };
      default: // task
        return {
          'id': r['id'],
          'title': r['title'],
          'description': r['description'],
          'due_date': r['due_date'],
          'created_at': r['created_at'],
          'source_conversation_id': r['source_conversation_id'],
          'is_completed': (r['is_completed'] as int? ?? 0) == 1,
        };
    }
  }

  // Conversation CRUD operations

  static Future<void> saveConversation(Conversation conversation) async {
    final db = await database;
    await db.insert(
      'conversations',
      {
        'id': conversation.id,
        'created_at': conversation.createdAt.millisecondsSinceEpoch,
        'title': conversation.title,
        'summary': conversation.summary,
        'transcript': jsonEncode(conversation.segments.map((s) => s.toJson()).toList()),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    onChange?.call();
  }

  static const _withAi =
      'SELECT c.*, a.data AS ai_data FROM conversations c LEFT JOIN conversation_ai a ON a.id = c.id';

  static Future<List<Conversation>> getConversations({int limit = 50}) async {
    final db = await database;
    final rows = await db.rawQuery('$_withAi ORDER BY c.created_at DESC LIMIT ?', [limit]);
    return rows.map((row) => Conversation.fromDbRow(row)).toList();
  }

  static Future<Conversation?> getConversation(String id) async {
    final db = await database;
    final rows = await db.rawQuery('$_withAi WHERE c.id = ?', [id]);
    if (rows.isEmpty) return null;
    return Conversation.fromDbRow(rows.first);
  }

  /// Deletes a conversation and everything made from it: its AI summary and
  /// the memories and reminders added from it (each deletion syncs to the NAS).
  static Future<void> deleteConversation(String id) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('conversations', where: 'id = ?', whereArgs: [id]);
      await txn.delete('conversation_ai', where: 'id = ?', whereArgs: [id]);
      await txn.delete('memories', where: 'source_conversation_id = ?', whereArgs: [id]);
      await txn.delete('tasks', where: 'source_conversation_id = ?', whereArgs: [id]);
    });
    onChange?.call();
  }

  /// Saves conversations transcribed at home (items of GET /v1/conversations).
  /// They came from the NAS, so their outbox rows are removed in the same
  /// transaction: nothing is sent back. A deleted item (merged into another
  /// conversation on the NAS) is removed here too. Returns how many changed.
  static Future<int> saveHomeConversations(List<Map<String, dynamic>> items) async {
    final db = await database;
    var changed = 0;
    await db.transaction((txn) async {
      for (final it in items) {
        final id = it['id'];
        if (id is! String) continue;
        final record = it['record'];
        if (it['deleted'] == true || record is! Map<String, dynamic>) {
          changed += await txn.delete('conversations', where: 'id = ?', whereArgs: [id]);
          await txn.delete('conversation_ai', where: 'id = ?', whereArgs: [id]);
        } else {
          final segments = (record['segments'] as List? ?? const [])
              .cast<Map<String, dynamic>>()
              .map((x) => TranscriptSegment.fromJson(x).toJson())
              .toList();
          final row = {
            'id': id,
            'created_at': (record['created_at'] as num).toInt(),
            'title': (record['title'] as String?) ?? '',
            'summary': (record['summary'] as String?) ?? '',
            'transcript': jsonEncode(segments),
          };
          final old = await txn.query('conversations', where: 'id = ?', whereArgs: [id]);
          if (old.isNotEmpty &&
              old.first['transcript'] == row['transcript'] &&
              old.first['created_at'] == row['created_at']) {
            continue;
          }
          await txn.insert('conversations', row, conflictAlgorithm: ConflictAlgorithm.replace);
          changed++;
        }
        await txn.delete('sync_outbox', where: 'entity = ? AND entity_id = ?', whereArgs: ['conversation', id]);
      }
    });
    if (changed > 0) onChange?.call();
    return changed;
  }

  /// Saves LLM summaries from the NAS (items of GET /v1/enrichment). Only
  /// finished ones are kept; a "skipped" or "failed" one clears any old row.
  /// Returns how many conversations changed.
  static Future<int> saveAiSummaries(List<Map<String, dynamic>> items) async {
    final db = await database;
    var changed = 0;
    await db.transaction((txn) async {
      for (final it in items) {
        final id = it['id'];
        if (id is! String) continue;
        if (it['status'] == 'done') {
          final data = jsonEncode(it);
          final old = await txn.query('conversation_ai', columns: ['data'], where: 'id = ?', whereArgs: [id]);
          if (old.isNotEmpty && old.first['data'] == data) continue;
          await txn.insert('conversation_ai', {'id': id, 'enriched_at': it['enriched_at'] ?? '', 'data': data},
              conflictAlgorithm: ConflictAlgorithm.replace);
          changed++;
        } else {
          changed += await txn.delete('conversation_ai', where: 'id = ?', whereArgs: [id]);
        }
      }
    });
    return changed;
  }

  static Future<String> getAllConversationsContext({int limit = 10}) async {
    final conversations = await getConversations(limit: limit);
    if (conversations.isEmpty) return '';
    
    return conversations.map((c) {
      return '''
--- Conversation from ${c.createdAt.toLocal()} ---
Title: ${c.title}
Summary: ${c.summary}
Transcript:
${c.transcript}
''';
    }).join('\n\n');
  }

  // Memory CRUD operations

  static Future<void> saveMemory(Memory memory) async {
    final db = await database;
    await db.insert(
      'memories',
      {
        'id': memory.id,
        'content': memory.content,
        'category': memory.category,
        'created_at': memory.createdAt.millisecondsSinceEpoch,
        'source_conversation_id': memory.sourceConversationId,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    onChange?.call();
  }

  static Future<List<Memory>> getMemories({int limit = 100}) async {
    final db = await database;
    final rows = await db.query(
      'memories',
      orderBy: 'created_at DESC',
      limit: limit,
    );
    return rows.map((row) => Memory.fromDbRow(row)).toList();
  }

  static Future<void> deleteMemory(String id) async {
    final db = await database;
    await db.delete('memories', where: 'id = ?', whereArgs: [id]);
    onChange?.call();
  }

  /// Update memory content
  static Future<void> updateMemory(String id, String content) async {
    final db = await database;
    await db.update(
      'memories',
      {'content': content},
      where: 'id = ?',
      whereArgs: [id],
    );
    onChange?.call();
  }

  /// Check if a similar memory already exists (for deduplication)
  static Future<bool> hasSimilarMemory(String content) async {
    final db = await database;
    final normalizedContent = content.toLowerCase().trim();
    
    final rows = await db.query('memories');
    for (final row in rows) {
      final existingContent = (row['content'] as String).toLowerCase().trim();
      // Check for high similarity (simple substring or exact match)
      if (existingContent == normalizedContent || 
          existingContent.contains(normalizedContent) ||
          normalizedContent.contains(existingContent)) {
        return true;
      }
    }
    return false;
  }

  // Task CRUD operations

  static Future<void> saveTask(Task task) async {
    final db = await database;
    await db.insert(
      'tasks',
      {
        'id': task.id,
        'title': task.title,
        'description': task.description,
        'due_date': task.dueDate?.millisecondsSinceEpoch,
        'created_at': task.createdAt.millisecondsSinceEpoch,
        'source_conversation_id': task.sourceConversationId,
        'is_completed': task.isCompleted ? 1 : 0,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    onChange?.call();
  }

  static Future<List<Task>> getTasks({int limit = 100}) async {
    final db = await database;
    final rows = await db.query(
      'tasks',
      orderBy: 'is_completed ASC, due_date ASC, created_at DESC',
      limit: limit,
    );
    return rows.map((row) => Task.fromDbRow(row)).toList();
  }

  static Future<void> updateTaskDue(String id, DateTime due) async {
    final db = await database;
    await db.update('tasks', {'due_date': due.millisecondsSinceEpoch}, where: 'id = ?', whereArgs: [id]);
    onChange?.call();
  }

  static Future<void> updateTaskFields(String id, {required String title, DateTime? due, bool clearDue = false}) async {
    final db = await database;
    await db.update(
      'tasks',
      {
        'title': title,
        if (due != null) 'due_date': due.millisecondsSinceEpoch,
        if (clearDue) 'due_date': null,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    onChange?.call();
  }

  static Future<void> updateTaskCompletion(String id, bool isCompleted) async {
    final db = await database;
    await db.update(
      'tasks',
      {'is_completed': isCompleted ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
    onChange?.call();
  }

  static Future<void> deleteTask(String id) async {
    final db = await database;
    await db.delete('tasks', where: 'id = ?', whereArgs: [id]);
    onChange?.call();
  }

  /// Check if a similar task already exists (for deduplication)
  static Future<bool> hasSimilarTask(String title) async {
    final db = await database;
    final normalizedTitle = title.toLowerCase().trim();
    
    final rows = await db.query('tasks', where: 'is_completed = 0');
    for (final row in rows) {
      final existingTitle = (row['title'] as String).toLowerCase().trim();
      if (existingTitle == normalizedTitle || 
          existingTitle.contains(normalizedTitle) ||
          normalizedTitle.contains(existingTitle)) {
        return true;
      }
    }
    return false;
  }

  /// Export all data for backup/sharing
  static Future<Map<String, dynamic>> exportAllData() async {
    final conversations = await getConversations(limit: 10000);
    final memories = await getMemories(limit: 10000);
    final tasks = await getTasks(limit: 10000);
    
    return {
      'export_date': DateTime.now().toIso8601String(),
      'app_version': '2.1.0',
      'conversations': conversations.map((c) => c.toJson()).toList(),
      'memories': memories.map((m) => m.toJson()).toList(),
      'tasks': tasks.map((t) => t.toJson()).toList(),
    };
  }
}
