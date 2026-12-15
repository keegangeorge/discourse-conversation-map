import Component from "@glimmer/component";
import { tracked } from "@glimmer/tracking";
import { on } from "@ember/modifier";
import { action } from "@ember/object";

export default class ConversationMapImage extends Component {
  @tracked failure = null;

  get source() {
    const image = this.args.image;
    const failed = this.failure?.image === image ? this.failure.urls : [];
    return [image.url, ...(image.fallbacks || [])].find(
      (url) => !failed.includes(url)
    );
  }

  get images() {
    return this.source ? [this.args.image] : [];
  }

  get pictureSources() {
    const image = this.args.image;
    return this.failure?.image === image && this.failure.pictureFailed
      ? []
      : image.pictureSources || [];
  }

  @action
  failed(event) {
    // An event from a superseded source must not discard the new selection.
    if (
      !event.currentTarget.isConnected ||
      event.currentTarget.getAttribute("src") !== this.source
    ) {
      return;
    }
    const image = this.args.image;
    const urls = this.failure?.image === image ? this.failure.urls : [];
    if (event.currentTarget.parentElement.tagName === "PICTURE") {
      // Native picture selection does not retry its img fallback after a source
      // fails. Retire the picture once, then use ordinary trusted img recovery.
      this.failure = { image, urls, pictureFailed: true };
    } else {
      this.failure = {
        image,
        urls: [...urls, this.source],
        pictureFailed: true,
      };
    }
  }

  <template>
    {{#each this.images key="@identity" as |image|}}
      {{#if this.pictureSources.length}}
        <picture>
          {{#each this.pictureSources as |pictureSource|}}
            <source
              media={{pictureSource.media}}
              sizes={{pictureSource.sizes}}
              srcset={{pictureSource.srcset}}
              type={{pictureSource.type}}
            />
          {{/each}}
          <img
            alt={{image.alt}}
            src={{this.source}}
            {{on "error" this.failed}}
          />
        </picture>
      {{else}}
        <img alt={{image.alt}} src={{this.source}} {{on "error" this.failed}} />
      {{/if}}
    {{/each}}
  </template>
}
