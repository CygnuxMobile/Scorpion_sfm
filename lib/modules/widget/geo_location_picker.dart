import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../config/app_colors.dart';
import '../../config/app_text_style.dart';
import '../../utils/api_handler.dart';
import 'loader.dart';

/// A place the user picked in the geo location search sheet.
class GeoLocationResult {
  final String address;
  final double latitude;
  final double longitude;

  const GeoLocationResult({required this.address, required this.latitude, required this.longitude});
}

/// Opens a bottom sheet that searches Google Places and returns the place the
/// user picked, or `null` when the sheet is closed without picking one.
///
/// The result always carries coordinates: a place is only returned after its
/// latitude / longitude were loaded.
Future<GeoLocationResult?> showGeoLocationPicker(BuildContext context, {required String googleApiKey}) {
  return showModalBottomSheet<GeoLocationResult>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: AppColors.whiteColor,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
    builder: (_) => _GeoLocationSheet(googleApiKey: googleApiKey),
  );
}

class _PlaceSuggestion {
  final String placeId;
  final String title;
  final String subtitle;
  final String fullText;

  const _PlaceSuggestion({required this.placeId, required this.title, required this.subtitle, required this.fullText});
}

class _GeoLocationSheet extends StatefulWidget {
  final String googleApiKey;

  const _GeoLocationSheet({required this.googleApiKey});

  @override
  State<_GeoLocationSheet> createState() => _GeoLocationSheetState();
}

class _GeoLocationSheetState extends State<_GeoLocationSheet> {
  static const String _autocompleteUrl = "https://places.googleapis.com/v1/places:autocomplete";
  static const String _placeDetailsUrl = "https://places.googleapis.com/v1/places/";
  static const Duration _debounceDuration = Duration(milliseconds: 500);

  final TextEditingController _searchController = TextEditingController();
  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      sendTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 15),
    ),
  );

  /// Groups the autocomplete requests and the final details request into one
  /// Google billing session.
  final String _sessionToken = const Uuid().v4();

  Timer? _debounce;
  CancelToken? _searchToken;

  List<_PlaceSuggestion> _suggestions = [];
  String _searchedQuery = "";
  String? _errorMessage;
  bool _isSearching = false;
  bool _isLoadingPlace = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _searchToken?.cancel();
    _searchController.dispose();
    _dio.close(force: true);
    super.dispose();
  }

  void _onQueryChanged(String text) {
    _debounce?.cancel();
    final query = text.trim();

    if (query.isEmpty) {
      _searchToken?.cancel();
      setState(() {
        _suggestions = [];
        _searchedQuery = "";
        _errorMessage = null;
        _isSearching = false;
      });
      return;
    }

    // Rebuild so the clear button appears as soon as there is text.
    setState(() {});
    _debounce = Timer(_debounceDuration, () => _search(query));
  }

  Future<void> _search(String query) async {
    _searchToken?.cancel();
    final token = _searchToken = CancelToken();

    setState(() {
      _isSearching = true;
      _errorMessage = null;
    });

    try {
      final response = await _dio.post(
        _autocompleteUrl,
        data: {
          "input": query,
          "languageCode": "en",
          "sessionToken": _sessionToken,
          // Prefer results inside India.
          "locationBias": {
            "rectangle": {
              "low": {"latitude": 8.0, "longitude": 68.0},
              "high": {"latitude": 37.0, "longitude": 97.0},
            },
          },
        },
        options: Options(
          headers: {
            "Content-Type": "application/json",
            "X-Goog-Api-Key": widget.googleApiKey,
            "X-Goog-FieldMask":
                "suggestions.placePrediction.placeId,"
                "suggestions.placePrediction.text.text,"
                "suggestions.placePrediction.structuredFormat.mainText.text,"
                "suggestions.placePrediction.structuredFormat.secondaryText.text",
          },
        ),
        cancelToken: token,
      );

      // A newer search started (or the sheet closed) while this one was running.
      if (!mounted || token != _searchToken) return;

      setState(() {
        _suggestions = _parseSuggestions(response.data);
        _searchedQuery = query;
        _isSearching = false;
      });
    } catch (e) {
      if (e is DioException && CancelToken.isCancel(e)) return;
      ApiHandler.logger.e("Geo location search failed: ${_describeError(e)}");
      if (!mounted || token != _searchToken) return;

      setState(() {
        _suggestions = [];
        _searchedQuery = query;
        _isSearching = false;
        _errorMessage = "Could not load locations. Please check your internet and try again.";
      });
    }
  }

  List<_PlaceSuggestion> _parseSuggestions(dynamic data) {
    if (data is! Map) return [];
    final suggestions = data["suggestions"];
    if (suggestions is! List) return [];

    final result = <_PlaceSuggestion>[];
    for (final item in suggestions) {
      if (item is! Map) continue;
      final prediction = item["placePrediction"];
      if (prediction is! Map) continue;

      final placeId = prediction["placeId"];
      if (placeId is! String || placeId.isEmpty) continue;

      final fullText = _textOf(prediction["text"]);
      final structured = prediction["structuredFormat"];
      final title = structured is Map ? _textOf(structured["mainText"]) : "";
      final subtitle = structured is Map ? _textOf(structured["secondaryText"]) : "";

      result.add(
        _PlaceSuggestion(
          placeId: placeId,
          title: title.isNotEmpty ? title : fullText,
          subtitle: subtitle,
          fullText: fullText.isNotEmpty ? fullText : title,
        ),
      );
    }
    return result;
  }

  String _textOf(dynamic node) {
    if (node is Map && node["text"] is String) return node["text"] as String;
    return "";
  }

  Future<void> _selectSuggestion(_PlaceSuggestion suggestion) async {
    if (_isLoadingPlace) return;
    FocusScope.of(context).unfocus();

    setState(() {
      _isLoadingPlace = true;
      _errorMessage = null;
    });

    try {
      final response = await _dio.get(
        "$_placeDetailsUrl${suggestion.placeId}",
        queryParameters: {"sessionToken": _sessionToken},
        options: Options(
          headers: {
            "X-Goog-Api-Key": widget.googleApiKey,
            "X-Goog-FieldMask": "formattedAddress,location",
          },
        ),
      );

      if (!mounted) return;

      final data = response.data;
      final location = data is Map ? data["location"] : null;
      final latitude = location is Map ? location["latitude"] : null;
      final longitude = location is Map ? location["longitude"] : null;

      if (latitude is! num || longitude is! num) {
        setState(() {
          _isLoadingPlace = false;
          _errorMessage = "Location details not found. Please select another place.";
        });
        return;
      }

      final formattedAddress = data is Map && data["formattedAddress"] is String ? (data["formattedAddress"] as String).trim() : "";

      Navigator.of(context).pop(
        GeoLocationResult(
          address: formattedAddress.isNotEmpty ? formattedAddress : suggestion.fullText,
          latitude: latitude.toDouble(),
          longitude: longitude.toDouble(),
        ),
      );
    } catch (e) {
      ApiHandler.logger.e("Geo location details failed: ${_describeError(e)}");
      if (!mounted) return;

      setState(() {
        _isLoadingPlace = false;
        _errorMessage = "Could not load this location. Please check your internet and try again.";
      });
    }
  }

  /// Google's own error message when there is one, without request headers
  /// (which carry the API key).
  String _describeError(Object error) {
    if (error is DioException) {
      final data = error.response?.data;
      if (data is Map && data["error"] is Map && data["error"]["message"] != null) {
        return "${error.response?.statusCode} ${data["error"]["message"]}";
      }
      return "${error.type.name} ${error.response?.statusCode ?? ""}".trim();
    }
    return error.runtimeType.toString();
  }

  void _clearSearch() {
    _searchController.clear();
    _onQueryChanged("");
  }

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);

    return Padding(
      // Keeps the sheet above the keyboard.
      padding: EdgeInsets.only(bottom: mediaQuery.viewInsets.bottom),
      child: SizedBox(
        height: mediaQuery.size.height * 0.8,
        child: Column(
          children: [
            const SizedBox(height: 10),
            Container(
              height: 4,
              width: 40,
              decoration: BoxDecoration(color: AppColors.boderColor, borderRadius: BorderRadius.circular(2)),
            ),
            Padding(
              padding: const EdgeInsets.only(left: 16, right: 4, top: 4),
              child: Row(
                children: [
                  Expanded(child: Text("Search Geo Location", style: AppTextStyle.bold.copyWith(fontSize: 18))),
                  IconButton(onPressed: () => Navigator.of(context).pop(), icon: const Icon(Icons.close)),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                controller: _searchController,
                autofocus: true,
                enabled: !_isLoadingPlace,
                textInputAction: TextInputAction.search,
                keyboardType: TextInputType.streetAddress,
                cursorColor: AppColors.grey,
                style: AppTextStyle.regular.copyWith(fontSize: 16, color: AppColors.black),
                onChanged: _onQueryChanged,
                decoration: InputDecoration(
                  hintText: "Type area, landmark or address",
                  hintStyle: AppTextStyle.regular.copyWith(fontSize: 14, color: AppColors.grey),
                  prefixIcon: const Icon(Icons.search, color: AppColors.grey),
                  suffixIcon: _searchController.text.isEmpty
                      ? null
                      : IconButton(onPressed: _clearSearch, icon: const Icon(Icons.close, color: AppColors.grey)),
                  filled: true,
                  fillColor: AppColors.whiteColor,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: const BorderSide(color: AppColors.boderColor, width: 1),
                  ),
                  disabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: const BorderSide(color: AppColors.boderColor, width: 1),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: const BorderSide(color: AppColors.primaryColor, width: 1),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              height: 2,
              child: _isLoadingPlace
                  ? const LinearProgressIndicator(color: AppColors.primaryColor, backgroundColor: AppColors.boderColor, minHeight: 2)
                  : null,
            ),
            Expanded(child: _buildResults()),
          ],
        ),
      ),
    );
  }

  Widget _buildResults() {
    if (_errorMessage != null) {
      final query = _searchController.text.trim();
      return _message(
        icon: Icons.error_outline,
        text: _errorMessage!,
        action: query.isEmpty || _isLoadingPlace
            ? null
            : TextButton(
                onPressed: () => _search(query),
                child: const Text("Retry", style: TextStyle(color: AppColors.primaryColor)),
              ),
      );
    }

    if (_suggestions.isEmpty) {
      if (_isSearching) return Center(child: loader());
      if (_searchedQuery.isNotEmpty) {
        return _message(icon: Icons.location_off_outlined, text: "No location found for \"$_searchedQuery\"");
      }
      return _message(icon: Icons.location_searching, text: "Search and select the meeting location");
    }

    return AbsorbPointer(
      absorbing: _isLoadingPlace,
      child: ListView.separated(
        padding: const EdgeInsets.only(bottom: 16),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        itemCount: _suggestions.length,
        separatorBuilder: (_, _) => const Divider(height: 1, color: AppColors.boderColor),
        itemBuilder: (context, index) {
          final suggestion = _suggestions[index];
          return InkWell(
            onTap: () => _selectSuggestion(suggestion),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                children: [
                  Icon(Icons.location_on_outlined, color: Colors.grey.shade600),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(suggestion.title, style: AppTextStyle.semiBold.copyWith(fontSize: 14, color: AppColors.black)),
                        if (suggestion.subtitle.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(suggestion.subtitle, style: AppTextStyle.regular.copyWith(fontSize: 12, color: Colors.grey.shade600)),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _message({required IconData icon, required String text, Widget? action}) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: Colors.grey.shade400),
            const SizedBox(height: 12),
            Text(text, textAlign: TextAlign.center, style: AppTextStyle.regular.copyWith(fontSize: 14, color: Colors.grey.shade600)),
            ?action,
          ],
        ),
      ),
    );
  }
}
