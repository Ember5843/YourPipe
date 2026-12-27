@Component
export struct PlaybackSectionTitle {
  @Prop title: ResourceStr;

  build() {
    Text(this.title)
      .fontSize($r('sys.float.Subtitle_S'))
      .fontColor($r('sys.color.font_secondary'))
      .fontWeight(FontWeight.Medium)
      .margin({ left: 8, top: 16, bottom: 8 })
      .width('100%')
  }
}
