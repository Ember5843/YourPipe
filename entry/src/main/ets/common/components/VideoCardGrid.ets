import { VideoItem } from 'youtube_core';
import { VideoMediaCard } from './VideoMediaCard';

/**
 * Grid-style video card. Reusable wrapper over VideoMediaCard so LazyForEach
 * recycles cards directly with high reuse hit rate.
 */
@Reusable
@Component
export struct VideoCardGrid {
  @Prop video: VideoItem;
  @Prop actionLabel: ResourceStr = '';
  @Prop actionType: string = '';
  @Prop enableOpen: boolean = true;
  @Prop typeLabel: ResourceStr = '';
  @Prop showAuthor: boolean = true;
  @Prop showViewCount: boolean = true;
  @Prop showLiveTag: boolean = true;
  @Prop useFavoriteToggle: boolean = false;
  onOpenVideo?: (video: VideoItem) => void;
  @State private reuseTick: number = 0;

  aboutToReuse(params: Record<string, Object>): void {
    this.onOpenVideo = params['onOpenVideo'] !== undefined
      ? (params['onOpenVideo'] as (video: VideoItem) => void)
      : undefined;
    this.reuseTick++;
  }

  build() {
    VideoMediaCard({
      video: this.video,
      layoutMode: 'grid',
      actionLabel: this.actionLabel,
      actionType: this.actionType,
      enableOpen: this.enableOpen,
      typeLabel: this.typeLabel,
      showAuthor: this.showAuthor,
      showViewCount: this.showViewCount,
      showLiveTag: this.showLiveTag,
      useFavoriteToggle: this.useFavoriteToggle,
      onOpenVideo: this.onOpenVideo,
      reuseTick: this.reuseTick
    })
  }
}
