import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:image_picker/image_picker.dart';

import '../core/media_type_groups.dart';

/// Lets the user choose photos and videos. iPhones use the photo library,
/// because the file picker there only shows the Files app.
Future<List<XFile>> pickPhotosAndVideos() => Platform.isIOS
    ? ImagePicker().pickMultipleMedia()
    : openFiles(acceptedTypeGroups: [imagesAndVideosTypeGroup]);

Future<List<XFile>> pickVideos() => Platform.isIOS
    ? ImagePicker().pickMultiVideo()
    : openFiles(acceptedTypeGroups: [videosTypeGroup]);
