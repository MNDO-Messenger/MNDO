import 'package:file_selector/file_selector.dart';

/// File picker filters. iOS throws unless every filter lists uniform type
/// identifiers, so extensions alone are not enough.
const XTypeGroup imagesAndVideosTypeGroup = XTypeGroup(
  label: 'Images and Videos',
  extensions: ['jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp', 'mp4', 'mov', 'avi'],
  uniformTypeIdentifiers: [
    'public.jpeg',
    'public.png',
    'org.webmproject.webp',
    'com.compuserve.gif',
    'com.microsoft.bmp',
    'public.mpeg-4',
    'com.apple.quicktime-movie',
    'public.avi',
  ],
);

const XTypeGroup videosTypeGroup = XTypeGroup(
  label: 'Videos',
  extensions: ['mp4', 'mov', 'avi', 'mkv', 'webm'],
  uniformTypeIdentifiers: ['public.movie'],
);

const XTypeGroup audioTypeGroup = XTypeGroup(
  label: 'Audio Files',
  extensions: ['mp3', 'wav', 'm4a', 'aac', 'ogg', 'flac'],
  uniformTypeIdentifiers: ['public.audio'],
);

const XTypeGroup documentsTypeGroup = XTypeGroup(label: 'Documents');

const XTypeGroup mediaAndDocumentsTypeGroup = XTypeGroup(
  label: 'Media and Documents',
  extensions: [
    'jpg',
    'jpeg',
    'png',
    'webp',
    'gif',
    'bmp',
    'mp4',
    'mov',
    'avi',
    'mkv',
    'webm',
    'mp3',
    'wav',
    'm4a',
    'aac',
    'ogg',
    'pdf',
    'doc',
    'docx',
    'zip',
    'txt',
  ],
  uniformTypeIdentifiers: ['public.data'],
);
