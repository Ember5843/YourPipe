import { SearchInfoItem, VideoItem } from 'youtube_core';

export interface HomeFeedChip {
  id: string;
  label: string;
  continuationToken: string;
  isSelected: boolean;
  isAllChip: boolean;
}

export interface HomeFeedSection {
  title: string;
  items: Array<VideoItem>;
  chipIndex?: number;
}

export interface VideoBuildResult {
  items: Array<VideoItem>;
  nextPageToken: string | null;
}

export interface SearchBuildResult {
  items: Array<SearchInfoItem>;
  nextPageToken: string | null;
}
