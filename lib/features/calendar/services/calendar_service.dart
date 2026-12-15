import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import 'package:bluebubbles/features/calendar/models/calendar_event.dart';
import 'package:bluebubbles/services/crm/supabase_service.dart';

/// Exception thrown when calendar operations fail
class CalendarException implements Exception {
  final String message;
  final Object? cause;

  CalendarException(this.message, {this.cause});

  @override
  String toString() => 'CalendarException: $message';
}

/// Service for managing calendar events in Supabase `calendar_events`.
///
/// Google Calendar sync is one-way (`sync-google-calendar` pulls the shared
/// organization calendar into Supabase hourly). CRM creates, edits, and
/// cancellations write directly to `calendar_events`.
class CalendarService {
  /// Shared MOYD Organization Google Calendar ID (same default as the
  /// `sync-google-calendar` edge function).
  static const String organizationCalendarId =
      'c_6592cac54ba266ece6da65d53f941b3cfa7a465d63cd569e745d3980fdba7a23@group.calendar.google.com';

  /// Public iCalendar (.ics) subscription URL for the shared MOYD calendar.
  static String get organizationCalendarIcsUrl =>
      'https://calendar.google.com/calendar/ical/${Uri.encodeComponent(organizationCalendarId)}/public/basic.ics';

  static final CalendarService _instance = CalendarService._internal();
  factory CalendarService() => _instance;
  CalendarService._internal();

  final CRMSupabaseService _supabase = CRMSupabaseService();
  final Uuid _uuid = const Uuid();

  bool get isReady => _supabase.isInitialized;

  SupabaseClient get _client => _supabase.client;

  /// Creates a new calendar event in Supabase `calendar_events`.
  Future<CalendarEvent> createEvent({
    required String title,
    String? description,
    String? location,
    required DateTime startTime,
    required DateTime endTime,
    bool isAllDay = false,
    String? recurrenceRule,
    String eventType = 'event', // 'event', 'committee', 'social', etc.
    String? committeeName,
    String? createdBy,
  }) async {
    await _ensureInitialized();

    final eventId = _uuid.v4();
    final now = DateTime.now();

    final event = CalendarEvent(
      id: eventId,
      createdAt: now,
      title: title,
      description: description,
      location: location,
      startTime: startTime,
      endTime: endTime,
      isAllDay: isAllDay,
      recurrenceRule: recurrenceRule,
      eventType: eventType,
      committeeName: committeeName,
      createdBy: createdBy,
      status: EventStatus.confirmed,
    );

    try {
      await _client.from('calendar_events').insert(event.toJson());
    } catch (e) {
      throw CalendarException('Failed to save event to database: $e', cause: e);
    }

    return event;
  }

  /// Updates an existing calendar event in Supabase `calendar_events`.
  Future<CalendarEvent> updateEvent({
    required CalendarEvent event,
    String? title,
    String? description,
    String? location,
    DateTime? startTime,
    DateTime? endTime,
    bool? isAllDay,
    String? recurrenceRule,
    String? eventType,
  }) async {
    await _ensureInitialized();

    final newTitle = title ?? event.title;
    final newDescription = description ?? event.description;
    final newLocation = location ?? event.location;
    final newStartTime = startTime ?? event.startTime;
    final newEndTime = endTime ?? event.endTime;
    final newAllDay = isAllDay ?? event.isAllDay;
    final newRecurrenceRule = recurrenceRule ?? event.recurrenceRule;
    final newEventType = eventType ?? event.eventType;

    // Update in database
    final updatedEvent = event.copyWith(
      title: newTitle,
      description: newDescription,
      location: newLocation,
      startTime: newStartTime,
      endTime: newEndTime,
      isAllDay: newAllDay,
      recurrenceRule: newRecurrenceRule,
      eventType: newEventType,
      updatedAt: DateTime.now(),
    );

    try {
      await _client
          .from('calendar_events')
          .update({
            'title': updatedEvent.title,
            'description': updatedEvent.description,
            'location': updatedEvent.location,
            'start_time': updatedEvent.startTime.toUtc().toIso8601String(),
            'end_time': updatedEvent.endTime.toUtc().toIso8601String(),
            'is_all_day': updatedEvent.isAllDay,
            'recurrence_rule': updatedEvent.recurrenceRule,
            'event_type': updatedEvent.eventType,
            'updated_at': updatedEvent.updatedAt!.toUtc().toIso8601String(),
          })
          .eq('id', event.id);
    } catch (e) {
      throw CalendarException('Failed to update event in database: $e', cause: e);
    }

    return updatedEvent;
  }

  /// Cancels (soft deletes) an event in Supabase `calendar_events`.
  Future<CalendarEvent> cancelEvent(CalendarEvent event) async {
    await _ensureInitialized();

    // Update status in database
    final now = DateTime.now();
    final cancelledEvent = event.copyWith(
      status: EventStatus.cancelled,
      updatedAt: now,
    );

    try {
      await _client
          .from('calendar_events')
          .update({
            'status': 'cancelled',
            'updated_at': now.toUtc().toIso8601String(),
          })
          .eq('id', event.id);
    } catch (e) {
      throw CalendarException('Failed to cancel event in database: $e', cause: e);
    }

    return cancelledEvent;
  }

  /// Gets events for a date range
  Future<List<CalendarEvent>> getEvents({
    required DateTime startDate,
    required DateTime endDate,
    String? committeeName,
    String? eventType,
    bool includeAll = false,
    int limit = 100,
  }) async {
    await _ensureInitialized();

    try {
      var query = _client
          .from('calendar_events')
          .select()
          .gte('start_time', startDate.toUtc().toIso8601String())
          .lte('start_time', endDate.toUtc().toIso8601String());

      if (!includeAll) {
        query = query.neq('status', 'cancelled');
      }

      if (committeeName != null) {
        query = query.eq('committee_name', committeeName);
      }

      if (eventType != null) {
        query = query.eq('event_type', eventType);
      }

      final data = await query
          .order('start_time', ascending: true)
          .limit(limit);

      return (data as List<dynamic>)
          .map((item) => CalendarEvent.fromJson(item as Map<String, dynamic>))
          .toList();
    } catch (e) {
      throw CalendarException('Failed to fetch events: $e', cause: e);
    }
  }

  /// Gets upcoming events
  Future<List<CalendarEvent>> getUpcomingEvents({
    String? committeeName,
    String? eventType,
    int limit = 10,
  }) async {
    await _ensureInitialized();

    try {
      var query = _client
          .from('calendar_events')
          .select()
          .gte('start_time', DateTime.now().toUtc().toIso8601String())
          .neq('status', 'cancelled');

      if (committeeName != null) {
        query = query.eq('committee_name', committeeName);
      }

      if (eventType != null) {
        query = query.eq('event_type', eventType);
      }

      final data = await query
          .order('start_time', ascending: true)
          .limit(limit);

      return (data as List<dynamic>)
          .map((item) => CalendarEvent.fromJson(item as Map<String, dynamic>))
          .toList();
    } catch (e) {
      throw CalendarException('Failed to fetch upcoming events: $e', cause: e);
    }
  }

  /// Gets events for a specific month - fetches ALL events by default
  Future<List<CalendarEvent>> getEventsForMonth(
    int year,
    int month, {
    bool filterByCommittee = false,
    String? committeeName,
  }) async {
    final startDate = DateTime.utc(year, month, 1);
    final endDate = DateTime.utc(year, month + 1, 0, 23, 59, 59);

    return getEvents(
      startDate: startDate,
      endDate: endDate,
      // Only filter by committee if explicitly requested
      committeeName: filterByCommittee ? committeeName : null,
    );
  }

  /// Gets ALL events for a date range (no committee filter)
  Future<List<CalendarEvent>> getAllEvents({
    required DateTime startDate,
    required DateTime endDate,
    int limit = 100,
  }) async {
    await _ensureInitialized();

    try {
      final data = await _client
          .from('calendar_events')
          .select()
          .gte('start_time', startDate.toUtc().toIso8601String())
          .lte('start_time', endDate.toUtc().toIso8601String())
          .neq('status', 'cancelled')
          .order('start_time', ascending: true)
          .limit(limit);

      return (data as List<dynamic>)
          .map((item) => CalendarEvent.fromJson(item as Map<String, dynamic>))
          .toList();
    } catch (e) {
      throw CalendarException('Failed to fetch events: $e', cause: e);
    }
  }

  /// Gets ALL upcoming events (no committee filter)
  Future<List<CalendarEvent>> getAllUpcomingEvents({int limit = 20}) async {
    await _ensureInitialized();

    try {
      final data = await _client
          .from('calendar_events')
          .select()
          .gte('start_time', DateTime.now().toUtc().toIso8601String())
          .neq('status', 'cancelled')
          .order('start_time', ascending: true)
          .limit(limit);

      return (data as List<dynamic>)
          .map((item) => CalendarEvent.fromJson(item as Map<String, dynamic>))
          .toList();
    } catch (e) {
      throw CalendarException('Failed to fetch upcoming events: $e', cause: e);
    }
  }

  /// Gets a single event by ID
  Future<CalendarEvent?> getEventById(String id) async {
    await _ensureInitialized();

    try {
      final data = await _client
          .from('calendar_events')
          .select()
          .eq('id', id)
          .maybeSingle();

      if (data == null) return null;
      return CalendarEvent.fromJson(data);
    } catch (e) {
      throw CalendarException('Failed to fetch event: $e', cause: e);
    }
  }

  // Private helper methods

  Future<void> _ensureInitialized() async {
    if (!_supabase.isInitialized) {
      try {
        await _supabase.initialize();
      } catch (e) {
        throw CalendarException('Failed to initialize Supabase: $e', cause: e);
      }
    }

    if (!_supabase.isInitialized) {
      throw CalendarException('Supabase is not configured');
    }
  }
}
