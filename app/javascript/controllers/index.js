// Stimulus controllers are registered here. Run ./bin/rails stimulus:manifest:update after you add one.
import { application } from "./application"

import ClipboardController from "./clipboard_controller"
application.register("clipboard", ClipboardController)

import CommandBarController from "./command_bar_controller"
application.register("command-bar", CommandBarController)

import CompactFormController from "./compact_form_controller"
application.register("compact-form", CompactFormController)

import FlashController from "./flash_controller"
application.register("flash", FlashController)

import FollowOfferController from "./follow_offer_controller"
application.register("follow-offer", FollowOfferController)

import PollController from "./poll_controller"
application.register("poll", PollController)

export { application }
