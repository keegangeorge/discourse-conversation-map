import Component from "@glimmer/component";
import { cached, tracked } from "@glimmer/tracking";
import { fn } from "@ember/helper";
import { on } from "@ember/modifier";
import { action } from "@ember/object";
import { service } from "@ember/service";
import { trustHTML } from "@ember/template";
import { modifier } from "ember-modifier";
import { ajax } from "discourse/lib/ajax";
import { headerOffset } from "discourse/lib/offset-calculator";
import DiscourseURL from "discourse/lib/url";
import Topic from "discourse/models/topic";
import dConcatClass from "discourse/ui-kit/helpers/d-concat-class";
import dIcon from "discourse/ui-kit/helpers/d-icon";
import { i18n } from "discourse-i18n";
import {
  clamp,
  configuredUploadBases,
  indexForPointer,
  inspectPost,
  percentForIndex,
  sampleIds,
} from "../lib/conversation-map.js";
import { mapSession } from "../lib/conversation-map-session.js";
import { layoutLandmarks } from "../lib/landmark-layout.js";
import PreviewLoader from "../lib/preview-loader.js";
import ScrubQueue from "../lib/scrub-queue.js";
import { navigateToPost } from "../lib/topic-navigation.js";
import ConversationMapMobile from "./conversation-map-mobile.gjs";
import ConversationMapPreview from "./conversation-map-preview.gjs";
import ConversationMapSurface from "./conversation-map-surface.gjs";

let mapSequence = 0;

export default class ConversationMap extends Component {
  @service appEvents;

  @tracked landmarkHeight = 0;
  @tracked ready = false;
  @tracked navigating = false;
  @tracked target = null;
  @tracked expanded = false;
  @tracked pinned = false;
  @tracked scrubbing = false;
  @tracked selectedIndex = null;
  @tracked currentNumber = 1;
  @tracked currentIndex = 0;
  @tracked visibleCount = 1;
  @tracked revision = 0;
  @tracked loading = false;
  @tracked previewFailed = false;
  @tracked navigationFailed = false;
  @tracked returning = null;
  @tracked lastReadId = null;
  previewId = `conversation-map-preview-${++mapSequence}`;

  // Stream refreshes invalidate eligibility even when its value stays true.
  // Only a topic change should reset a gesture or its reading anchor.
  setup = modifier((element, [topicId]) => {
    const generation = ++this.#generation;
    this.#eligibilityKey = null;
    this.#frame = requestAnimationFrame(() => {
      this.#frame = null;
      if (generation !== this.#generation) {
        return;
      }
      this.#topicId = topicId;
      this.#cache.clear();
      this.#loadedSnapshots = new WeakMap();
      this.#numbers.clear();
      this.#cooked.clear();
      this.#sampled = false;
      this._streamSnapshot = null;
      this.returning = mapSession(
        topicId,
        this.args.topic.last_read_post_id
      ).anchor;
      this.expanded = false;
      this.pinned = false;
      this.scrubbing = false;
      this.selectedIndex = null;
      this.lastReadId = mapSession(
        topicId,
        this.args.topic.last_read_post_id
      ).lastReadId;
      this.currentNumber =
        this.args.topic.current_post_number || this.args.topic.currentPost || 1;
      const area = element
        .closest(".timeline-container")
        ?.querySelector(".timeline-scrollarea");
      this.target = area;
      this.collectPosts();
      this.ready = true;
      this.currentIndex = Math.max(
        0,
        this.stream.indexOf(
          this.args.topic.postStream.posts.find(
            (post) => post.post_number === this.currentNumber
          )?.id
        )
      );
    });
    this.appEvents.on("topic:current-post-scrolled", this.scrolled);
    return () => {
      this.#topicId = null;
      this.#invalidate();
      cancelAnimationFrame(this.#frame);
      cancelAnimationFrame(this.#scrollFrame);
      this.#scrollFrame = null;
      cancelAnimationFrame(this.#stateFrame);
      cancelAnimationFrame(this.#pointerFrame);
      this.#pointerFrame = null;
      this.#clearTimers();
      this.#scrubQueue.cancel();
      this.appEvents.off("topic:current-post-scrolled", this.scrolled);
    };
  });

  syncMobile = modifier((_element, [active, ready]) => {
    if (!this.args.mobile || !ready) {
      return;
    }
    const frame = requestAnimationFrame(() => {
      if (active) {
        this.open();
      } else {
        this.close();
      }
    });
    return () => cancelAnimationFrame(frame);
  });

  watchEligibility = modifier((_element, [enabled, filterKey]) => {
    const key = `${this.args.topic.id}:${enabled}:${filterKey}`;
    if (this.#eligibilityKey && this.#eligibilityKey !== key) {
      this.#invalidate();
      const generation = this.#generation;
      cancelAnimationFrame(this.#stateFrame);
      this.#stateFrame = requestAnimationFrame(() => {
        this.#stateFrame = null;
        if (generation === this.#generation) {
          this.close();
          this.#sampled = false;
        }
      });
    }
    this.#eligibilityKey = key;
  });
  mountMap = modifier((element, [expanded]) => {
    this.#mapElement = element;
    const parent = element.parentElement;
    parent.classList.add("has-conversation-map");
    parent.classList.toggle("is-conversation-map-expanded", expanded);
    parent.addEventListener("pointerenter", this.enter);
    parent.addEventListener("pointerleave", this.leave);
    element.addEventListener("focusin", this.focusEntered);
    element.addEventListener("focusout", this.focusLeft);
    document.addEventListener("pointerdown", this.dismissOutside);
    return () => {
      parent.removeEventListener("pointerenter", this.enter);
      parent.removeEventListener("pointerleave", this.leave);
      element.removeEventListener("focusin", this.focusEntered);
      element.removeEventListener("focusout", this.focusLeft);
      document.removeEventListener("pointerdown", this.dismissOutside);
      this.#mapElement = null;
      parent.classList.remove(
        "has-conversation-map",
        "is-conversation-map-expanded"
      );
    };
  });

  fitPreview = modifier((element) => {
    let frame;
    const measure = () => {
      frame = null;
      const available = Math.max(
        0,
        window.innerHeight - element.getBoundingClientRect().top - 8
      );
      element.style.setProperty(
        "--map-preview-available-height",
        `${available}px`
      );
    };
    const schedule = () => {
      if (frame == null) {
        frame = requestAnimationFrame(measure);
      }
    };
    const observer = new ResizeObserver(schedule);
    observer.observe(element);
    observer.observe(element.parentElement);
    window.addEventListener("resize", schedule);
    window.addEventListener("scroll", schedule, true);
    schedule();
    return () => {
      cancelAnimationFrame(frame);
      observer.disconnect();
      window.removeEventListener("resize", schedule);
      window.removeEventListener("scroll", schedule, true);
    };
  });

  measureLandmarks = modifier((element) => {
    const observer = new ResizeObserver(() => {
      this.landmarkHeight = element.clientHeight;
    });
    observer.observe(element);
    return () => observer.disconnect();
  });

  #numbers = new Map();
  #pointerFrame;
  #pointerEvent;
  #captureElement;
  #pointerId;
  #cache = new Map();
  #uploadBases;
  #loadedSnapshots = new WeakMap();
  #cooked = new Map();
  #topicId;
  #sampled = false;
  #openTimer;
  #closeTimer;
  #previewTimer;
  #frame;
  #generation = 0;
  #eligibilityKey;
  #navigationRequest;
  #mapElement;
  #hovered = false;
  #scrollFrame;
  #stateFrame;
  #lastScrollEvent;
  #loader = new PreviewLoader(
    (ids) => {
      const xhr = ajax(`/t/${this.#topicId}/posts.json`, {
        data: { post_ids: ids, include_suggested: false },
        ignoreUnsent: false,
      });
      const response = xhr.then((json) => json?.post_stream?.posts || []);
      response.abort = () => xhr.abort();
      return response;
    },
    (posts) => {
      if (!this.#topicId || this.isDestroying || !this.enabled) {
        return;
      }
      let changed = false;
      for (const post of posts) {
        changed = this.#remember(post) || changed;
      }
      if (changed) {
        this.revision++;
      }
    }
  );
  #selection = 0;

  #scrubBounds = null;
  #scrubY = null;

  #scrubQueue = new ScrubQueue(
    (request, isCurrent) => this.#performNavigation(request, isCurrent),
    100,
    () => {},
    (request) => request.id ?? `post:${request.number}:${request.offset ?? ""}`
  );
  @tracked _streamSnapshot = null;

  // The core footer is absolutely positioned and reserves no space above
  // topic actions. Keep Return in the scrollarea wrapper's normal flow so
  // the sticky timeline includes its height when it reaches the topic end.
  get returnTarget() {
    return this.target?.parentElement;
  }

  get landmarkLayout() {
    return layoutLandmarks(
      this.landmarks,
      this.landmarkHeight,
      this.stream.length
    );
  }

  get landmarkContentStyle() {
    return trustHTML(`height: ${this.landmarkLayout.contentHeight}px;`);
  }

  get directLandmarks() {
    const { centers } = this.landmarkLayout;
    return this.landmarks.map((mark, index) => ({
      ...mark,
      style: trustHTML(`top: ${centers[index]}px;`),
    }));
  }

  get enabled() {
    const stream = this.args.topic.postStream;
    return (
      (this.args.mobile || !this.args.fullscreen) &&
      !stream.isMegaTopic &&
      !this.args.topic.is_nested_view &&
      this.filterKey === "{}" &&
      stream.stream.length >= settings.minimum_posts
    );
  }

  get mapLabel() {
    return i18n(
      themePrefix(this.args.mobile ? "mobile_map_label" : "map_label")
    );
  }

  get filterKey() {
    return JSON.stringify(this.args.topic.postStream.streamFilters || {});
  }

  @cached
  get streamIndex() {
    return new Map(this.stream.map((id, index) => [id, index]));
  }

  get stream() {
    return this._streamSnapshot || this.args.topic.postStream.stream;
  }

  get readingLabel() {
    return i18n(themePrefix("reading"), {
      current: this.currentIndex + 1,
      total: this.stream.length,
    });
  }

  get positionLabel() {
    return i18n(themePrefix("position"), {
      current: (this.selectedIndex ?? this.currentIndex) + 1,
      total: this.stream.length,
    });
  }

  get staysLabel() {
    return i18n(themePrefix(this.returning ? "reading_position" : "stays"), {
      number: this.currentNumber,
    });
  }

  get returnLabel() {
    return i18n(themePrefix("return_to"), { number: this.returning?.number });
  }

  get currentStyle() {
    const height = clamp(
      (this.visibleCount / Math.max(this.stream.length, 1)) * 100,
      4,
      18
    );
    return trustHTML(
      `top: ${Math.min(percentForIndex(this.currentIndex, this.stream.length), 100 - height)}%; height: ${height}%;`
    );
  }

  get viewportStyle() {
    if (!this.args.mobile) {
      return this.currentStyle;
    }
    const position = percentForIndex(
      this.selectedIndex ?? this.currentIndex,
      this.stream.length
    );
    return trustHTML(
      `top: clamp(0px, calc(${position}% - 12px), calc(100% - 24px)); height: 24px;`
    );
  }

  get showPreviewCursor() {
    return this.expanded && !this.args.mobile;
  }

  get cursorStyle() {
    return this.positionStyle(this.selectedIndex ?? this.currentIndex);
  }

  get lastReadStyle() {
    const index = this.streamIndex.get(this.lastReadId) ?? -1;
    return index >= 0 ? this.positionStyle(index) : null;
  }

  @cached
  get ticks() {
    const count = Math.min(this.stream.length, 70);
    return Array.from({ length: count }, (_, index) => ({
      key: index,
      style: trustHTML(`top: ${percentForIndex(index, count)}%;`),
    }));
  }

  get inspectedPosts() {
    return this.revision ? [...this.#cache.values()] : [];
  }

  get sliderValue() {
    return (this.selectedIndex ?? this.currentIndex) + 1;
  }

  @cached
  get landmarks() {
    const landmarks = new Map();
    const add = (id, kind, icon, number) => {
      const index = this.streamIndex.get(Number(id)) ?? -1;
      if (index >= 0) {
        landmarks.set(Number(id), {
          id: Number(id),
          index,
          number,
          kind,
          icon,
          label: i18n(themePrefix(kind)),
          destinationLabel: i18n(themePrefix("landmark_destination"), {
            label: i18n(themePrefix(kind)),
            number,
          }),
          style: this.positionStyle(index),
        });
      }
    };
    for (const post of this.inspectedPosts) {
      if (/^(assigned|reassigned)/.test(post.actionCode || "")) {
        add(post.id, "assigned", "user-plus", post.number);
      }
    }
    for (const [id, assignment] of Object.entries(
      this.args.topic.indirectly_assigned_to || {}
    )) {
      add(id, "assigned", "user-plus", assignment.post_number);
    }
    for (const bookmark of this.args.topic.bookmarks || []) {
      if (bookmark.bookmarkable_type === "Post") {
        add(
          bookmark.bookmarkable_id,
          "saved",
          "bookmark",
          bookmark.post_number
        );
      }
    }
    for (const answer of this.args.topic.accepted_answers || []) {
      add(answer.id, "answer", "check", answer.post_number);
    }
    return [...landmarks.values()]
      .sort((a, b) => {
        const priority = { answer: 0, saved: 1, assigned: 2 };
        return priority[a.kind] - priority[b.kind] || a.index - b.index;
      })
      .slice(0, 32)
      .sort((a, b) => a.index - b.index);
  }

  @cached
  get media() {
    const occupied = new Set();
    return this.inspectedPosts
      .filter((post) => post.kind !== "post")
      .map((post) => {
        const index = this.streamIndex.get(post.id) ?? -1;
        return {
          ...post,
          index,
          style: this.positionStyle(index),
          icon:
            post.kind === "code"
              ? "code"
              : post.kind === "video"
                ? "play"
                : "image",
        };
      })
      .filter((post) => post.index >= 0)
      .sort((a, b) => a.index - b.index)
      .filter((post) => {
        const bucket = Math.floor(
          percentForIndex(post.index, this.stream.length) / 9
        );
        if (occupied.has(bucket)) {
          return false;
        }
        occupied.add(bucket);
        return true;
      });
  }

  get failed() {
    // Native scrolling can supply a preview after its own request has failed.
    // That recovery must not hide a separate full-post navigation failure.
    return this.navigationFailed || (this.previewFailed && !this.preview);
  }

  get preview() {
    return this.inspectedPosts.find(
      (post) => post.id === this.stream[this.selectedIndex]
    );
  }

  get previewLabel() {
    const mark = this.landmarks.find(
      (item) => item.index === this.selectedIndex
    );
    if (mark) {
      return mark.label;
    }
    return this.preview?.kind === "gallery"
      ? i18n(themePrefix("gallery"), { count: this.preview.imageCount })
      : i18n(themePrefix(this.preview?.kind || "post"));
  }

  get previewDate() {
    return this.preview?.date
      ? new Intl.DateTimeFormat(document.documentElement.lang || "en", {
          month: "short",
          day: "numeric",
        }).format(new Date(this.preview.date))
      : "";
  }

  get assignee() {
    return (
      this.args.topic.assigned_to_user?.username ||
      this.args.topic.assigned_to_group?.name
    );
  }

  positionStyle(index) {
    return trustHTML(`top: ${percentForIndex(index, this.stream.length)}%;`);
  }

  collectPosts() {
    let changed = false;
    for (const post of this.args.topic.postStream.posts) {
      const snapshot = [
        post.id,
        post.post_number,
        post.cooked,
        post.username,
        post.created_at,
        post.action_code,
        post.hidden,
        post.deleted_at,
      ];
      const previous = this.#loadedSnapshots.get(post);
      if (previous?.every((value, index) => value === snapshot[index])) {
        continue;
      }
      this.#loadedSnapshots.set(post, snapshot);
      changed = this.#remember(post) || changed;
    }
    if (changed) {
      this.revision++;
    }
  }

  @action
  scrolled(event) {
    this.#lastScrollEvent = event;
    if (!this.#scrollFrame) {
      this.#scrollFrame = requestAnimationFrame(() => {
        this.#scrollFrame = null;
        if (!this.#topicId) {
          return;
        }
        const liveStream = this.args.topic.postStream;
        const id = liveStream.stream[this.#lastScrollEvent.postIndex - 1];
        this.currentIndex = this.streamIndex.get(id) ?? this.currentIndex;
        const post = liveStream.posts.find((item) => item.id === id);
        this.currentNumber = post?.post_number || this.currentNumber;
        this.visibleCount =
          liveStream.posts.filter((item) => {
            const rect = document
              .getElementById(`post_${item.post_number}`)
              ?.getBoundingClientRect();
            return (
              rect &&
              rect.bottom > headerOffset() &&
              rect.top < window.innerHeight
            );
          }).length || 1;
        this.collectPosts();
      });
    }
  }

  @action
  enter(event) {
    this.#hovered = true;
    clearTimeout(this.#closeTimer);
    if (event.pointerType === "touch" || this.expanded) {
      return;
    }
    clearTimeout(this.#openTimer);
    this.#openTimer = setTimeout(() => this.open(), 180);
  }

  @action
  leave() {
    this.#hovered = false;
    clearTimeout(this.#openTimer);
    if (!this.pinned && !this.scrubbing) {
      this.#closeTimer = setTimeout(() => {
        if (
          !this.#hovered &&
          !this.#mapElement?.contains(document.activeElement)
        ) {
          this.close();
        }
      }, 320);
    }
  }

  @action
  focusEntered() {
    clearTimeout(this.#closeTimer);
  }

  @action
  focusLeft() {
    if (!this.#hovered) {
      this.leave();
    }
  }

  @action
  open() {
    if (!this.enabled || !this.#topicId) {
      return;
    }
    clearTimeout(this.#closeTimer);
    if (!this.expanded) {
      this._streamSnapshot = [...this.args.topic.postStream.stream];
      this.expanded = true;
      this.collectPosts();
      this.select(this.currentIndex);
      this.#sample();
    }
  }

  @action
  dismissOutside(event) {
    if (
      this.args.mobile ||
      !this.expanded ||
      this.scrubbing ||
      event.button !== 0 ||
      this.#mapElement?.parentElement.contains(event.target)
    ) {
      return;
    }
    // Keep the timeline's near-map safe region. Elsewhere, let the pointer
    // target receive its ordinary focus and activation without a slider detour.
    this.close({ restoreFocus: false });
  }

  @action
  close({ restoreFocus = true } = {}) {
    this.#releaseCapture();
    cancelAnimationFrame(this.#pointerFrame);
    this.#pointerFrame = null;
    const shouldRestoreFocus =
      restoreFocus &&
      this.#mapElement
        ?.querySelector(".conversation-map__preview")
        ?.contains(document.activeElement);
    this.#clearTimers();
    this.#scrubQueue.cancel();
    this.#navigationRequest?.abort();
    this.#loader.cancel();
    this.#sampled = false;
    this.scrubbing = false;
    this.#scrubBounds = null;
    this.expanded = false;
    this.pinned = false;
    this._streamSnapshot = null;
    this.selectedIndex = null;
    this.#selection++;
    if (shouldRestoreFocus) {
      this.target
        ?.querySelector(".conversation-map__track")
        ?.focus({ preventScroll: true });
    }
  }

  @action
  move(event) {
    if (!this.expanded || this.pinned || event.pointerType === "touch") {
      return;
    }
    const rect = event.currentTarget.getBoundingClientRect();
    this.select(
      indexForPointer(event.clientY, rect.top, rect.height, this.stream.length)
    );
  }

  @action
  startScrub(event) {
    this.#captureElement = event.currentTarget;
    this.#pointerId = event.pointerId;
    this.#scrubQueue.cancel();
    this.#navigationRequest?.abort();
    this.#scrubBounds = event.currentTarget.getBoundingClientRect();
    this.#scrubY = null;
    this.open();
    this.pinned = true;
    this.scrubbing = true;
    if (!this.args.mobile) {
      this.#rememberReturnAnchor();
    }
    this.#updateScrub(event, true);
  }

  @action
  moveScrub(event) {
    if (this.scrubbing) {
      this.#pointerEvent = event;
      if (!this.#pointerFrame) {
        this.#pointerFrame = requestAnimationFrame(() => {
          this.#pointerFrame = null;
          this.#updateScrub(this.#pointerEvent);
        });
      }
    }
  }

  @action
  endScrub(event) {
    cancelAnimationFrame(this.#pointerFrame);
    this.#pointerFrame = null;
    if (this.scrubbing) {
      this.#updateScrub(event, true);
      this.scrubbing = false;
      this.#scrubBounds = null;
    }
    this.#captureElement = null;
  }

  @action
  cancelScrub() {
    this.#captureElement = null;
    cancelAnimationFrame(this.#pointerFrame);
    this.#pointerFrame = null;
    this.#scrubQueue.cancel();
    this.#navigationRequest?.abort();
    this.scrubbing = false;
    this.#scrubBounds = null;
  }

  @action
  select(index) {
    index = clamp(index, 0, this.stream.length - 1);
    if (index === this.selectedIndex) {
      return;
    }
    const direction =
      Math.sign(index - (this.selectedIndex ?? this.currentIndex)) || 1;
    this.selectedIndex = index;
    this.previewFailed = false;
    this.navigationFailed = false;
    clearTimeout(this.#previewTimer);
    const selection = ++this.#selection;
    const id = this.stream[index];
    this.loading = !this.#cache.has(id);
    if (this.loading) {
      this.#previewTimer = setTimeout(
        async () => {
          try {
            const nearby = [1, 2]
              .map((step) => this.stream[index + direction * step])
              .filter(Boolean);
            await this.#fetch([id], true);
            if (selection === this.#selection && this.#topicId) {
              this.previewFailed = !this.#cache.has(id);
              this.#fetch(nearby).catch(() => {});
            }
          } catch {
            if (selection === this.#selection && this.#topicId) {
              // Native scrolling may have cached this post while the redundant
              // preview request was in flight. Its failure cannot erase that.
              this.previewFailed = !this.#cache.has(id);
            }
          } finally {
            if (selection === this.#selection && this.#topicId) {
              this.loading = false;
            }
          }
        },
        this.scrubbing ? 60 : 140
      );
    }
  }

  @action
  previewLandmark(index) {
    this.select(index);
  }

  @action
  selectLandmark(index) {
    if (this.args.mobile) {
      this.select(index);
      return;
    }
    this.open();
    this.pinned = true;
    this.#rememberReturnAnchor();
    this.select(index);
    // A landmark click is a new navigation intent, not another scrub update.
    this.#scrubQueue.cancel();
    this.#scrubQueue.request({ id: this.stream[index] }, true);
  }

  @action
  landmarkKeydown(event) {
    if (event.key === "Escape") {
      this.keydown(event);
    }
  }

  @action
  step(delta) {
    this.select((this.selectedIndex ?? this.currentIndex) + delta);
  }

  @action
  keydown(event) {
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      if (this.args.mobile) {
        this.dismissMobile();
      } else {
        this.close();
      }
      this.target
        ?.querySelector(".conversation-map__track")
        ?.focus({ preventScroll: true });
      return;
    }
    if (event.target !== event.currentTarget) {
      return;
    }
    const steps = {
      ArrowDown: 1,
      ArrowUp: -1,
      ArrowRight: 1,
      ArrowLeft: -1,
      PageDown: 10,
      PageUp: -10,
    };
    if (
      event.key in steps ||
      ["Home", "End", "Enter", " "].includes(event.key)
    ) {
      event.preventDefault();
      event.stopPropagation();
      // Holding Enter to open a preview must not also commit navigation.
      // Directional keys still repeat so the slider remains easy to explore.
      if (event.key === "Enter" && event.repeat) {
        return;
      }
      const wasOpen = this.expanded;
      this.open();
      this.pinned = true;
      if (event.key in steps) {
        this.step(steps[event.key]);
      } else if (event.key === "Home" || event.key === "End") {
        this.select(event.key === "Home" ? 0 : this.stream.length - 1);
      } else if (event.key === "Enter" && wasOpen && this.preview) {
        this.readPost();
      }
    }
  }

  @action
  readPost() {
    if (!this.preview || this.loading) {
      return;
    }
    const number = this.preview.number;
    const previewSelection = !this.args.mobile
      ? { stream: [...this.stream], index: this.selectedIndex }
      : null;
    // A cached preview can survive a failed full-post navigation. An explicit
    // retry must not require selecting a different position first.
    this.navigationFailed = false;
    this.#rememberReturnAnchor();
    if (!this.args.mobile) {
      this.close();
    }
    this.#scrubQueue.request({ number, previewSelection }, true);
  }

  @action
  returnToReading(event) {
    const anchor = this.returning;
    if (!anchor) {
      return;
    }
    if (!this.args.mobile) {
      this.close();
    }
    const focusedReturn = !this.args.mobile ? event?.currentTarget : null;
    const returnControl =
      this.args.mobile &&
      event?.currentTarget?.classList.contains(
        "conversation-map-mobile-return"
      ) &&
      document.activeElement === event.currentTarget
        ? event.currentTarget
        : null;
    this.#scrubQueue.request(
      {
        number: anchor.number,
        offset: anchor.offset,
        returnAnchor: anchor,
        focusedReturn:
          focusedReturn === document.activeElement ? focusedReturn : null,
        returnControl,
      },
      true
    );
  }

  @action
  dismissMobile() {
    const focused = document.activeElement;
    const navigation = focused
      ?.closest(".conversation-map-sheet")
      ?.closest(".topic-navigation");
    const path = window.location.pathname;
    this.close();
    if (this.args.active) {
      this.appEvents.trigger("topic:toggle-progress-expansion");
    }
    if (!navigation) {
      return;
    }
    // After widening an open sheet, dismissal destroys its mobile component.
    // The compact progress modifier can no longer restore focus; hand it to
    // the equivalent desktop slider instead, without focusing during teardown.
    requestAnimationFrame(() => {
      if (
        !navigation.isConnected ||
        window.location.pathname !== path ||
        navigation.querySelector(".conversation-map-sheet[open]") ||
        (document.activeElement !== document.body &&
          document.activeElement !== focused)
      ) {
        return;
      }
      const track = navigation.querySelector(
        ".conversation-map:not(.is-mobile) .conversation-map__track"
      );
      if (track?.getClientRects().length) {
        track.focus({ preventScroll: true });
      }
    });
  }

  #releaseCapture() {
    const element = this.#captureElement;
    this.#captureElement = null;
    if (element?.hasPointerCapture(this.#pointerId)) {
      element.releasePointerCapture(this.#pointerId);
    }
  }

  #rememberReturnAnchor() {
    if (!this.returning) {
      const top = headerOffset();
      const visible = this.args.topic.postStream.posts
        .map((post) => ({
          number: post.post_number,
          rect: document
            .getElementById(`post_${post.post_number}`)
            ?.getBoundingClientRect(),
        }))
        .filter(
          ({ rect }) =>
            rect && rect.bottom > top && rect.top < window.innerHeight
        )
        .sort((a, b) => a.rect.top - b.rect.top)[0];
      this.returning = {
        number: visible?.number ?? this.currentNumber,
        offset: visible?.rect.top,
      };
      mapSession(this.#topicId).anchor = this.returning;
    }
  }

  #updateScrub(event, immediate = false) {
    // Navigation can reposition the timeline during a drag. A new vertical
    // pointer position maps to the rail the user can actually see now.
    // Reuse that mapping for a stationary pointer (including pointerup), so
    // navigation-driven layout changes alone cannot change the selection.
    if (event.clientY !== this.#scrubY) {
      this.#scrubBounds =
        this.#captureElement?.getBoundingClientRect() ?? this.#scrubBounds;
      this.#scrubY = event.clientY;
    }
    const bounds = this.#scrubBounds;
    if (!bounds) {
      return;
    }
    const index = indexForPointer(
      event.clientY,
      bounds.top,
      bounds.height,
      this.stream.length
    );
    this.select(index);
    if (!this.args.mobile) {
      this.#scrubQueue.request({ id: this.stream[index] }, immediate);
    }
  }

  async #performNavigation(request, isCurrent) {
    const generation = this.#generation;
    const selection = this.#selection;
    const valid = () =>
      isCurrent() &&
      generation === this.#generation &&
      this.enabled &&
      !!this.#topicId;
    const ownsPreview = () => valid() && selection === this.#selection;
    try {
      if (request.id) {
        if (!this.#numbers.has(request.id)) {
          await this.#fetch([request.id], true);
        }
        if (!valid()) {
          return;
        }
        const number = this.#numbers.get(request.id);
        if (
          !number ||
          !this.args.topic.postStream.stream.includes(request.id)
        ) {
          if (ownsPreview()) {
            this.navigationFailed = true;
          }
          return false;
        }
        request = { ...request, number };
      }
      this.navigating = true;
      const success = await this.#navigate(request, valid, ownsPreview);
      if (
        success &&
        valid() &&
        request.returnAnchor === this.returning &&
        request.returnAnchor
      ) {
        if (
          request.focusedReturn?.isConnected &&
          document.activeElement === request.focusedReturn
        ) {
          this.target
            ?.querySelector(".conversation-map__track")
            ?.focus({ preventScroll: true });
        }
        const progress = request.returnControl
          ?.closest(".topic-navigation")
          ?.querySelector("#topic-progress");
        mapSession(this.args.topic.id).anchor = null;
        this.returning = null;
        // Move focus before removing the compact button, and only for the
        // successful request that still owns this anchor and focus.
        if (
          progress?.isConnected &&
          (document.activeElement === request.returnControl ||
            document.activeElement === document.body)
        ) {
          progress.focus({ preventScroll: true });
        }
      }
      if (success && valid() && this.args.mobile) {
        this.dismissMobile();
      }
      return success;
    } catch {
      if (ownsPreview()) {
        this.navigationFailed = true;
      }
      return false;
    } finally {
      if (!this.isDestroying) {
        this.navigating = false;
      }
    }
  }

  #invalidate() {
    this.#releaseCapture();
    this.#generation++;
    this.#selection++;
    this.#clearTimers();
    this.#scrubQueue.cancel();
    this.#navigationRequest?.abort();
    this.#loader.cancel();
  }

  #clearTimers() {
    clearTimeout(this.#openTimer);
    clearTimeout(this.#closeTimer);
    clearTimeout(this.#previewTimer);
  }

  #remember(post) {
    if (!post?.id) {
      return;
    }
    if (post.hidden || post.deleted_at) {
      const deleted = this.#cache.delete(post.id);
      this.#cooked.delete(post.id);
      this.#numbers.delete(post.id);
      return deleted;
    }
    this.#numbers.set(post.id, post.post_number);
    if (this.#numbers.size > 512) {
      this.#numbers.delete(this.#numbers.keys().next().value);
    }
    const cachedPost = this.#cache.get(post.id);
    if (
      this.#cooked.get(post.id) !== post.cooked ||
      cachedPost?.username !== post.username ||
      cachedPost?.date !== post.created_at ||
      cachedPost?.actionCode !== post.action_code
    ) {
      this.#cache.set(
        post.id,
        inspectPost(
          post,
          window.location.origin,
          (this.#uploadBases ??= configuredUploadBases(
            document.getElementById("data-discourse-setup")?.dataset,
            window.location.origin
          ))
        )
      );
      this.#cooked.set(post.id, post.cooked);
      if (this.#cache.size > 160) {
        // Ordinary topic scrolling must not evict the preview being inspected.
        // Hidden/deleted posts still take the explicit removal path above.
        const selectedId = this.stream[this.selectedIndex];
        const oldest = [...this.#cache.keys()].find((id) => id !== selectedId);
        this.#cache.delete(oldest);
        this.#cooked.delete(oldest);
      }
      return true;
    }
    return false;
  }

  async #fetch(ids, priority = false) {
    ids = ids.filter((id) => id && !this.#cache.has(id));
    if (!ids.length || !this.#topicId || !this.enabled) {
      return;
    }
    const missing = [];
    let changed = false;
    for (const id of ids) {
      const loaded = this.args.topic.postStream.posts.find(
        (post) => post.id === id
      );
      if (loaded) {
        changed = this.#remember(loaded) || changed;
      } else {
        missing.push(id);
      }
    }
    if (changed) {
      this.revision++;
    }
    if (missing.length) {
      await this.#loader.load(missing, { priority });
    }
  }

  async #sample() {
    if (this.#sampled) {
      return;
    }
    this.#sampled = true;
    const ids = sampleIds(
      this.stream,
      settings.sample_posts,
      new Set(this.#cache.keys())
    );
    const landmarks = this.landmarks.slice(0, 8).map((mark) => mark.id);
    try {
      await this.#fetch([...new Set([...ids, ...landmarks])]);
    } catch {
      // Sampling is optional; a failed request must leave native navigation usable.
    }
  }

  async #navigate(request, isCurrent, ownsPreview) {
    const topic = this.args.topic;
    const stream = topic.postStream;
    try {
      const success = await navigateToPost(
        request,
        {
          isLoaded: (number) =>
            stream.posts.some(
              (post) =>
                post.post_number === number && !post.hidden && !post.deleted_at
            ),
          load: async (number) => {
            const xhr = ajax(`/t/${topic.id}/${number}.json`, {
              data: { include_suggested: false },
              ignoreUnsent: false,
            });
            this.#navigationRequest = xhr;
            try {
              const json = await xhr;
              if (
                !json?.post_stream?.posts?.some(
                  (post) =>
                    post.post_number === number &&
                    !post.hidden &&
                    !post.deleted_at
                )
              ) {
                throw new Error("Post is unavailable");
              }
              return json;
            } finally {
              if (this.#navigationRequest === xhr) {
                this.#navigationRequest = null;
              }
            }
          },
          commit: (json) => {
            topic.updateFromJson(json);
            stream.updateFromJson(json.post_stream);
            this.collectPosts();
            stream.setProperties({
              timelineLookup: json.timeline_lookup,
              loaded: true,
            });
          },
          jump: (number, offset) => {
            DiscourseURL.replaceState(topic.urlForPostNumber(number));
            DiscourseURL.jumpToPost(number, { originalTopOffset: offset });
          },
        },
        isCurrent
      );
      if (success) {
        await Topic.applyTransformations([topic]);
      }
      return success;
    } catch {
      // A pending Open post may outlive a newer mobile preview selection.
      // Its failure cannot declare that newer preview unavailable.
      if (ownsPreview()) {
        // Desktop closes before navigating. Restore only the failed request's
        // selection, never one superseded by a new selection or dismissal.
        if (request.previewSelection) {
          this._streamSnapshot = request.previewSelection.stream;
          this.selectedIndex = request.previewSelection.index;
        }
        this.navigationFailed = true;
        this.expanded = true;
        this.pinned = true;
      }
      return false;
    }
  }

  <template>
    <span
      class="conversation-map-mount"
      {{this.setup @topic.id}}
      {{this.watchEligibility this.enabled this.filterKey}}
      {{this.syncMobile @active this.ready}}
    ></span>
    {{#if @mobile}}
      {{#if this.enabled}}
        <ConversationMapMobile
          @active={{@active}}
          @compact={{@compact}}
          @map={{this}}
        />
      {{/if}}
    {{else}}
      {{#if (and this.enabled this.target)}}
        {{#in-element this.target insertBefore=null}}
          <div
            class={{dConcatClass
              "conversation-map"
              (if this.expanded "is-expanded")
            }}
            {{this.mountMap this.expanded}}
          >
            <ConversationMapSurface @map={{this}} />
            <span
              class="conversation-map__reading"
              style={{this.currentStyle}}
            >{{this.readingLabel}}</span>
            {{#if this.expanded}}
              <section
                aria-busy={{if this.loading "true" "false"}}
                aria-label={{i18n (themePrefix "title")}}
                class="conversation-map__preview"
                id={{this.previewId}}
                role="dialog"
                tabindex="-1"
                {{this.fitPreview}}
                {{on "keydown" this.keydown}}
              >
                <header class="conversation-map__header"><span
                  >{{this.previewLabel}}</span><button
                    aria-label={{i18n (themePrefix "close")}}
                    class="conversation-map__close"
                    type="button"
                    {{on "click" this.close}}
                  >{{dIcon "xmark"}}</button></header>
                <div
                  aria-label={{i18n (themePrefix "landmarks")}}
                  class="conversation-map__landmarks"
                >
                  {{#each this.landmarks as |mark|}}<button
                      class={{dConcatClass "conversation-map__chip" mark.kind}}
                      title={{mark.label}}
                      type="button"
                      {{on "pointerenter" (fn this.previewLandmark mark.index)}}
                      {{on "focus" (fn this.previewLandmark mark.index)}}
                      {{on "click" (fn this.selectLandmark mark.index)}}
                    >{{dIcon mark.icon}} #{{mark.number}}</button>{{/each}}
                </div>
                <ConversationMapPreview @map={{this}} />
                <footer class="conversation-map__footer"><span
                  >{{this.staysLabel}}</span><div><button
                      aria-label={{i18n (themePrefix "previous")}}
                      type="button"
                      {{on "click" (fn this.step -1)}}
                    >{{dIcon "chevron-up"}}</button><button
                      aria-label={{i18n (themePrefix "next")}}
                      type="button"
                      {{on "click" (fn this.step 1)}}
                    >{{dIcon "chevron-down"}}</button></div></footer>
                {{#if this.assignee}}<div
                    class="conversation-map__assigned"
                  >{{dIcon "user-plus"}}
                    {{i18n (themePrefix "assigned")}}:
                    {{this.assignee}}</div>{{/if}}

              </section>
            {{/if}}
          </div>
        {{/in-element}}
      {{/if}}
      {{#if (and this.enabled this.returning this.returnTarget)}}
        {{#in-element this.returnTarget insertBefore=null}}
          <div class="conversation-map-return-row">
            <button
              class="conversation-map-return btn btn-default"
              type="button"
              {{on "click" this.returnToReading}}
            >{{dIcon "arrow-rotate-left"}} {{this.returnLabel}}</button>
          </div>
        {{/in-element}}
      {{/if}}
    {{/if}}
  </template>
}
