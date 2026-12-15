import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:postgrest/postgrest.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:bluebubbles/models/crm/chapter.dart';
import 'package:bluebubbles/models/crm/meeting.dart';
import 'package:bluebubbles/models/crm/member.dart';
import 'package:bluebubbles/services/crm/supabase_service.dart';
import 'package:bluebubbles/utils/postgrest_filters.dart';

enum GlobalSearchItemType { member, chapter, meeting, transcript, document }

class GlobalSearchResults {
  const GlobalSearchResults({
    required this.query,
    this.members = const <Member>[],
    this.chapters = const <Chapter>[],
    this.meetings = const <Meeting>[],
    this.transcripts = const <GlobalSearchTranscript>[],
    this.documents = const <GlobalSearchDocument>[],
  });

  final String query;
  final List<Member> members;
  final List<Chapter> chapters;
  final List<Meeting> meetings;
  final List<GlobalSearchTranscript> transcripts;
  final List<GlobalSearchDocument> documents;

  bool get isEmpty =>
      members.isEmpty &&
      chapters.isEmpty &&
      meetings.isEmpty &&
      transcripts.isEmpty &&
      documents.isEmpty;

  Map<GlobalSearchItemType, int> get facetCounts {
    final counts = <GlobalSearchItemType, int>{};
    if (members.isNotEmpty) {
      counts[GlobalSearchItemType.member] = members.length;
    }
    if (chapters.isNotEmpty) {
      counts[GlobalSearchItemType.chapter] = chapters.length;
    }
    if (meetings.isNotEmpty) {
      counts[GlobalSearchItemType.meeting] = meetings.length;
    }
    if (transcripts.isNotEmpty) {
      counts[GlobalSearchItemType.transcript] = transcripts.length;
    }
    if (documents.isNotEmpty) {
      counts[GlobalSearchItemType.document] = documents.length;
    }
    return counts;
  }

  List<GlobalSearchResultItem> items([GlobalSearchItemType? facet]) {
    final filtered = <GlobalSearchResultItem>[];

    void addAll(GlobalSearchItemType type, Iterable<Object> entries) {
      if (facet != null && facet != type) {
        return;
      }
      for (final entry in entries) {
        filtered.add(GlobalSearchResultItem(type: type, payload: entry));
      }
    }

    addAll(GlobalSearchItemType.member, members);
    addAll(GlobalSearchItemType.chapter, chapters);
    addAll(GlobalSearchItemType.meeting, meetings);
    addAll(GlobalSearchItemType.transcript, transcripts);
    addAll(GlobalSearchItemType.document, documents);

    return filtered;
  }
}

class GlobalSearchResultItem {
  const GlobalSearchResultItem({
    required this.type,
    required this.payload,
  });

  final GlobalSearchItemType type;
  final Object payload;
}

DateTime? _tryParseDateTime(Object? value) {
  if (value == null) return null;
  if (value is DateTime) {
    return value.toLocal();
  }
  if (value is int) {
    return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true).toLocal();
  }
  if (value is String && value.isNotEmpty) {
    final parsed = DateTime.tryParse(value);
    if (parsed != null) {
      return parsed.toLocal();
    }

    final millis = int.tryParse(value);
    if (millis != null) {
      return DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true).toLocal();
    }
  }
  return null;
}

class GlobalSearchTranscript {
  const GlobalSearchTranscript({
    required this.id,
    this.meetingId,
    this.meetingTitle,
    this.title,
    this.summary,
    this.storageUri,
    this.createdAt,
  });

  final String id;
  final String? meetingId;
  final String? meetingTitle;
  final String? title;
  final String? summary;
  final String? storageUri;
  final DateTime? createdAt;

  static GlobalSearchTranscript fromMeetingRow(Map<String, dynamic> json) {
    final idValue = json['id']?.toString() ?? '';
    final meetingTitle = json['meeting_title']?.toString().trim();
    final createdAt = _tryParseDateTime(json['meeting_date']);
    final rawPath = json['transcript_file_path']?.toString().trim();

    String? storageUri;
    if (rawPath != null && rawPath.isNotEmpty) {
      if (rawPath.startsWith('storage://') || rawPath.startsWith('http')) {
        storageUri = rawPath;
      } else {
        final normalized = rawPath.startsWith('/') ? rawPath.substring(1) : rawPath;
        storageUri = 'storage://meetings/$normalized';
      }
    }

    final rawSummary = json['executive_recap']?.toString().trim();
    final summary = (rawSummary != null && rawSummary.length > 180)
        ? '${rawSummary.substring(0, 177)}...'
        : rawSummary;

    final fileName = (rawPath != null && rawPath.isNotEmpty)
        ? rawPath.split('/').last
        : null;

    return GlobalSearchTranscript(
      id: idValue,
      meetingId: idValue.isEmpty ? null : idValue,
      meetingTitle: null,
      title: (meetingTitle != null && meetingTitle.isNotEmpty)
          ? '$meetingTitle Transcript'
          : (fileName ?? 'Transcript'),
      summary: summary,
      storageUri: storageUri,
      createdAt: createdAt,
    );
  }
}

class GlobalSearchDocument {
  const GlobalSearchDocument({
    required this.bucket,
    required this.path,
    required this.name,
    this.sizeBytes,
    this.updatedAt,
    this.createdAt,
  });

  final String bucket;
  final String path;
  final String name;
  final int? sizeBytes;
  final DateTime? updatedAt;
  final DateTime? createdAt;

  String get storageUri => 'storage://$bucket/$path';
}

class GlobalSearchService {
  GlobalSearchService._();

  static final GlobalSearchService _instance = GlobalSearchService._();

  factory GlobalSearchService() => _instance;

  final CRMSupabaseService _supabase = CRMSupabaseService();

  bool get isReady => _supabase.isInitialized;

  Future<GlobalSearchResults> search(String rawQuery) async {
    final query = rawQuery.trim();
    if (query.isEmpty || !isReady) {
      return GlobalSearchResults(query: query);
    }

    final futures = await Future.wait<List<Object>>([
      _searchMembers(query),
      _searchChapters(query),
      _searchMeetings(query),
      _searchTranscripts(query),
      _enumerateDocuments(query),
    ]);

    final members = futures[0].whereType<Member>().toList();
    final chapters = futures[1].whereType<Chapter>().toList();
    final meetings = futures[2].whereType<Meeting>().toList();
    final transcripts = futures[3].whereType<GlobalSearchTranscript>().toList();
    final documents = futures[4].whereType<GlobalSearchDocument>().toList();

    return GlobalSearchResults(
      query: query,
      members: members,
      chapters: chapters,
      meetings: meetings,
      transcripts: transcripts,
      documents: documents,
    );
  }

  Future<List<Object>> _searchMembers(String rawQuery) async {
    if (!isReady) return const [];

    try {
      final client = _supabase.client;
      var query = client.from('members').select();
      query = query.or(buildIlikeOrClauses(
        const ['name', 'email', 'phone', 'phone_e164', 'county', 'chapter_name'],
        rawQuery,
      ));
      final response = await query.limit(25);
      final rows = _coerceList(response);
      final members = rows
          .map((row) => Member.fromJson(row))
          .toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      return members;
    } catch (error) {
      debugPrint('⚠️ CRM global search (members) failed: $error');
      return const [];
    }
  }

  /// Chapters by name, school or abbreviation. Archived rows (duplicates and
  /// non-answers staff set aside) stay out; chartered chapters come first.
  Future<List<Object>> _searchChapters(String rawQuery) async {
    if (!isReady) return const [];

    try {
      final client = _supabase.client;
      var query = client.from('chapters').select();
      query = query.or(buildIlikeOrClauses(
        const ['chapter_name', 'standardized_name', 'school_name', 'name_abbreviation'],
        rawQuery,
      ));
      final response = await query.limit(25);
      final rows = _coerceList(response);
      final chapters = rows
          .map(Chapter.fromJson)
          .where((chapter) => chapter.status != 'archived')
          .toList()
        ..sort((a, b) {
          if (a.isChartered != b.isChartered) return a.isChartered ? -1 : 1;
          return a.chapterName.toLowerCase().compareTo(b.chapterName.toLowerCase());
        });
      return chapters;
    } catch (error) {
      debugPrint('⚠️ CRM global search (chapters) failed: $error');
      return const [];
    }
  }

  Future<List<Object>> _searchMeetings(String rawQuery) async {
    if (!isReady) return const [];

    try {
      final client = _supabase.client;
      var query = client.from('meetings').select('*');
      query = query.or(buildIlikeOrClauses(
        const [
          'meeting_title',
          'action_items',
          'executive_recap',
          'discussion_highlights',
          'decisions_rationales',
          'risks_open_questions',
        ],
        rawQuery,
      ));
      final response = await query.limit(25);
      final rows = _coerceList(response);
      final meetings = rows
          .map((row) => Meeting.fromJson(row, includeAttendance: false))
          .toList()
        ..sort((a, b) => b.meetingDate.compareTo(a.meetingDate));
      return meetings;
    } catch (error) {
      debugPrint('⚠️ CRM global search (meetings) failed: $error');
      return const [];
    }
  }

  Future<List<Object>> _searchTranscripts(String rawQuery) async {
    if (!isReady) return const [];

    try {
      final client = _supabase.client;
      var query = client
          .from('meetings')
          .select(
            'id, meeting_title, meeting_date, transcript_file_path, executive_recap',
          )
          .not('transcript_file_path', 'is', null)
          .neq('transcript_file_path', '');
      query = query.or(buildIlikeOrClauses(
        const [
          'meeting_title',
          'transcript_file_path',
          'executive_recap',
          'discussion_highlights',
        ],
        rawQuery,
      ));
      final response = await query.order('meeting_date', ascending: false).limit(25);
      final rows = _coerceList(response);
      final transcripts = rows
          .map(GlobalSearchTranscript.fromMeetingRow)
          .where((transcript) => transcript.id.isNotEmpty && transcript.storageUri != null)
          .toList()
        ..sort((a, b) {
          final aDate = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final bDate = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          return bDate.compareTo(aDate);
        });
      return transcripts;
    } on PostgrestException catch (error) {
      debugPrint('⚠️ CRM global search (transcripts) unavailable: ${error.message}');
      return const [];
    } catch (error) {
      debugPrint('⚠️ CRM global search (transcripts) failed: $error');
      return const [];
    }
  }

  Future<List<Object>> _enumerateDocuments(String rawTerm) async {
    if (!isReady) return const [];

    final lowerTerm = rawTerm.trim().toLowerCase();
    final client = _supabase.client;
    final results = <GlobalSearchDocument>[];

    final scopes = <_StorageScope>[
      const _StorageScope(bucket: 'meetings', prefixes: <String>['transcripts', 'documents']),
      const _StorageScope(bucket: 'chapter-documents', prefixes: <String>['']),
    ];

    for (final scope in scopes) {
      for (final prefix in scope.prefixes) {
        try {
          final objects = await client.storage.from(scope.bucket).list(
                path: prefix,
                searchOptions: const SearchOptions(limit: 100),
              );
          for (final object in objects) {
            if (object.id == null || object.name.isEmpty) {
              continue; // directories or invalid entries
            }

            final relativePath = prefix.isEmpty ? object.name : '$prefix/${object.name}';
            final compareTarget = relativePath.toLowerCase();
            if (lowerTerm.isNotEmpty &&
                !object.name.toLowerCase().contains(lowerTerm) &&
                !compareTarget.contains(lowerTerm)) {
              continue;
            }

            final size = object.metadata?['size'];
            results.add(
              GlobalSearchDocument(
                bucket: scope.bucket,
                path: relativePath,
                name: object.name,
                sizeBytes: size is num ? size.toInt() : null,
                createdAt: _tryParseDateTime(object.createdAt),
                updatedAt: _tryParseDateTime(object.updatedAt),
              ),
            );
          }
        } on StorageException catch (error) {
          debugPrint('⚠️ CRM global search (storage ${scope.bucket}) failed: ${error.message}');
        } catch (error) {
          debugPrint('⚠️ CRM global search (storage ${scope.bucket}) error: $error');
        }
      }
    }

    results.sort((a, b) {
      final aDate = a.updatedAt ?? a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final bDate = b.updatedAt ?? b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      return bDate.compareTo(aDate);
    });

    return results.take(30).toList();
  }

  static List<Map<String, dynamic>> _coerceList(dynamic response) {
    if (response is List) {
      return response
          .whereType<Map>()
          .map((raw) => raw.map((key, dynamic value) => MapEntry(key.toString(), value)))
          .toList();
    }
    return const [];
  }

}

class _StorageScope {
  const _StorageScope({
    required this.bucket,
    required this.prefixes,
  });

  final String bucket;
  final List<String> prefixes;
}
