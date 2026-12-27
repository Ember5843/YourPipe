/**
 * Shared media thumbnail surface.
 * Uses ImageFit.Contain so portrait frames are not cropped.
 * On load failure for YouTube /vi/ stills, steps down: maxres → hq720 → sd → hq → mq.
 */
import { NetworkProxyStatus } from '../NetworkProxyConfig';
import { FONT_CAPTION_M_VP } from './MediaCardTokens';

@Component
export struct MediaThumb {
  @StorageProp('networkProxyStatus') private proxyStatus: NetworkProxyStatus = new NetworkProxyStatus();
  @Prop @Watch('onImageUrlPropChange') imageUrl: string = '';
  @Prop placeholderColor: string = '';
  @Prop thumbId: string = '';
  /** Fixed size mode (list rows). Ignored when fillParent is true. */
  @Prop widthVp: number = 160;
  @Prop heightVp: number = 90;
  /** Fill parent box (grid / banner). Pair with useAspectRatio for 16:9. */
  @Prop fillParent: boolean = false;
  @Prop useAspectRatio: boolean = false;
  /** Fill contain letterbox areas with a darkened cover copy of the thumbnail. */
  @Prop useCoverBackdrop: boolean = false;
  @Prop borderRadiusVp: number = 6;
  @Prop showLive: boolean = false;
  @Prop isLive: boolean = false;
  @Prop isPremium: boolean = false;
  @Prop requiresMembership: boolean = false;
  /** Optional string tag (e.g. "播放列表"). Resource labels should be resolved by caller. */
  @Prop typeLabel: string = '';
  /** 替换图（如 DeArrow）加载失败时的原始缩略图。 */
  @Prop fallbackImageUrl: string = '';
  /** 左上角角标（已本地化的短文本，例如 "AI"）；空串不显示。 */
  @Prop cornerLabel: string = '';
  @Prop cornerLabelColor: string = '#D32F2F';
  /** 右下角时长胶囊文本（非直播且非空时展示）。 */
  @Prop durationText: string = '';
  @State private displayUrl: string = '';
  @State private fallbackIndex: number = 0;
  private fallbackUrls: string[] = [];
  private fallbackUsed: boolean = false;

  aboutToAppear(): void {
    this.resetImageChain(this.imageUrl);
  }

  onImageUrlPropChange(): void {
    this.resetImageChain(this.imageUrl);
  }

  private bgColor(): ResourceColor {
    if (this.placeholderColor && this.placeholderColor.length > 0) {
      return this.placeholderColor;
    }
    return $r('app.color.yourtube_icon_hint');
  }

  private hasTopLeftBadges(): boolean {
    return this.cornerLabel.length > 0 || this.isPremium || this.requiresMembership || this.typeLabel.length > 0;
  }

  private resetImageChain(url: string): void {
    this.fallbackUrls = MediaThumb.buildFallbackChain(url);
    this.fallbackIndex = 0;
    this.fallbackUsed = false;
    this.displayUrl = this.fallbackUrls.length > 0 ? this.fallbackUrls[0] : '';
  }

  /** 卡片首请求档 URL（五级回退链首项）；列表预取必须与 Image 首请求 URL 一致才能命中同一缓存 */
  static firstChoiceUrl(url: string): string {
    const chain: string[] = MediaThumb.buildFallbackChain(url);
    return chain.length > 0 ? chain[0] : '';
  }

  private static buildFallbackChain(url: string): string[] {
    const input = (url || '').trim();
    if (input.length === 0) {
      return [];
    }
    const match = /(?:^https?:\/\/)?(?:i\d*\.)?ytimg\.com\/vi(?:_webp)?\/([^/]+)\//i.exec(input);
    if (!match || !match[1]) {
      return [input];
    }
    const videoId = match[1];
    const chain: string[] = [
      `https://i.ytimg.com/vi/${videoId}/maxresdefault.jpg`,
      `https://i.ytimg.com/vi/${videoId}/hq720.jpg`,
      `https://i.ytimg.com/vi/${videoId}/sddefault.jpg`,
      `https://i.ytimg.com/vi/${videoId}/hqdefault.jpg`,
      `https://i.ytimg.com/vi/${videoId}/mqdefault.jpg`
    ];
    // Prefer original first if it is already a high-quality non-standard path
    const normalized = input.startsWith('//') ? `https:${input}` :
      (input.startsWith('http://') ? `https://${input.slice('http://'.length)}` : input);
    if (chain.indexOf(normalized) < 0) {
      return [normalized].concat(chain);
    }
    // Start from the original tier so we don't re-request a known-bad higher tier forever
    const start = chain.indexOf(normalized);
    return chain.slice(start >= 0 ? start : 0);
  }

  private onImageError(): void {
    if (this.fallbackIndex + 1 < this.fallbackUrls.length) {
      this.fallbackIndex = this.fallbackIndex + 1;
      this.displayUrl = this.fallbackUrls[this.fallbackIndex];
      return;
    }
    // 替换图（DeArrow）或所有档位都失败：回退到原始缩略图一次。
    if (!this.fallbackUsed && this.fallbackImageUrl.length > 0
      && this.fallbackImageUrl !== this.displayUrl) {
      this.fallbackUsed = true;
      this.fallbackUrls = MediaThumb.buildFallbackChain(this.fallbackImageUrl);
      this.fallbackIndex = 0;
      this.displayUrl = this.fallbackUrls.length > 0 ? this.fallbackUrls[0] : '';
      return;
    }
    this.displayUrl = '';
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      if (this.displayUrl && this.displayUrl.length > 0 &&
        (!this.proxyStatus.enabled || this.proxyStatus.state === 'ready')) {
        if (this.useCoverBackdrop) {
          Image(this.displayUrl)
            .width(this.fillParent ? '100%' : this.widthVp)
            .height(this.fillParent ? '100%' : this.heightVp)
            .objectFit(ImageFit.Cover)
            .borderRadius(this.borderRadiusVp)

          Rect()
            .width(this.fillParent ? '100%' : this.widthVp)
            .height(this.fillParent ? '100%' : this.heightVp)
            .fill('#73000000')
            .radius(this.borderRadiusVp)
        }

        if (this.thumbId.length > 0) {
          Image(this.displayUrl)
            .id(this.thumbId)
            .width(this.fillParent ? '100%' : this.widthVp)
            .height(this.fillParent ? '100%' : this.heightVp)
            .objectFit(ImageFit.Contain)
            .borderRadius(this.borderRadiusVp)
            .onError(() => {
              this.onImageError();
            })
        } else {
          Image(this.displayUrl)
            .width(this.fillParent ? '100%' : this.widthVp)
            .height(this.fillParent ? '100%' : this.heightVp)
            .objectFit(ImageFit.Contain)
            .borderRadius(this.borderRadiusVp)
            .onError(() => {
              this.onImageError();
            })
        }
      } else {
        Rect()
          .width(this.fillParent ? '100%' : this.widthVp)
          .height(this.fillParent ? '100%' : this.heightVp)
          .fill(this.bgColor())
          .radius(this.borderRadiusVp)
      }

      if (this.hasTopLeftBadges()) {
        Row({ space: 4 }) {
          if (this.cornerLabel.length > 0) {
            Text(this.cornerLabel)
              .fontSize(FONT_CAPTION_M_VP)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .backgroundColor(this.cornerLabelColor)
              .padding({ left: 5, right: 5, top: 2, bottom: 2 })
              .borderRadius(4)
          }

          if (this.isPremium) {
            Text($r('app.string.yt_label_premium'))
              .fontSize(FONT_CAPTION_M_VP)
              .fontWeight(FontWeight.Medium)
              .fontColor('#1F1F1F')
              .backgroundColor('#FFD700')
              .padding({ left: 5, right: 5, top: 2, bottom: 2 })
              .borderRadius(4)
          }

          if (this.requiresMembership) {
            Text($r('app.string.yt_label_members_only'))
              .fontSize(FONT_CAPTION_M_VP)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.yourtube_text_inverse'))
              .backgroundColor('#15803D')
              .padding({ left: 5, right: 5, top: 2, bottom: 2 })
              .borderRadius(4)
          }

          if (this.typeLabel.length > 0) {
            Text(this.typeLabel)
              .fontSize(FONT_CAPTION_M_VP)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.yourtube_text_inverse'))
              .backgroundColor('rgba(0, 0, 0, 0.72)')
              .padding({ left: 5, right: 5, top: 2, bottom: 2 })
              .borderRadius(4)
          }
        }
        .position({ x: 6, y: 6 })
      }

      if (this.showLive && this.isLive) {
        // Reuse player LIVE style: red dot + LIVE label.
        Row({ space: 4 }) {
          Circle({ width: 6, height: 6 }).fill($r('app.color.yourtube_rec_indicator'))
          Text($r('app.string.yt_label_live'))
            .fontSize(FONT_CAPTION_M_VP)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.yourtube_text_inverse'))
        }
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        .backgroundColor($r('app.color.yourtube_bg_live_tag'))
        .borderRadius(4)
        .margin({ right: 6, bottom: 6 })
      } else if (this.durationText.length > 0) {
        Text(this.durationText)
          .fontSize(FONT_CAPTION_M_VP)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .fontFeature('"tnum" 1')
          .backgroundColor('rgba(0, 0, 0, 0.78)')
          .padding({ left: 5, right: 5, top: 2, bottom: 2 })
          .borderRadius(4)
          .margin({ right: 6, bottom: 6 })
      }
    }
    .width(this.fillParent ? '100%' : this.widthVp)
    .height(this.fillParent && !this.useAspectRatio ? '100%' : (this.fillParent ? undefined : this.heightVp))
    .aspectRatio(this.fillParent && this.useAspectRatio ? (16 / 9) : undefined)
    .borderRadius(this.borderRadiusVp)
    .clip(true)
    .backgroundColor(this.bgColor())
  }
}
