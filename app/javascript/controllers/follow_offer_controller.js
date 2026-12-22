import { Controller } from "@hotwired/stimulus"

// The most characters of the list that go into the request: a server refuses a long URL. The rest of
// a longer list has no say in whether the offer shows. The form itself always sends every line.
const MAX_LIST = 2000

// The "Keep watching until" part of the archive form. It shows for repositories only, and the
// server decides what a repository is: when the list of URLs changes, this asks for the form again
// with the new list and takes only the follow_offer frame from it. Each new frame gets the tick and the
// day that the person set, also after a URL in between that had no offer.
export default class extends Controller {
  static targets = ["url", "tick", "day"]
  static values = { url: String }

  disconnect() {
    clearTimeout(this.timer)
  }

  tickTargetConnected(element) {
    this.ticked ??= element.checked
    element.checked = this.ticked
  }

  dayTargetConnected(element) {
    this.day ??= element.value
    element.value = this.day
  }

  refresh() {
    clearTimeout(this.timer)
    this.timer = setTimeout(() => this.load(), 250)
  }

  load() {
    const url = new URL(this.urlValue, document.baseURI)
    url.searchParams.set("url", this.urlTarget.value.slice(0, MAX_LIST))
    this.element.querySelector("turbo-frame#follow_offer").src = url.href
  }

  remember() {
    this.ticked = this.tickTarget.checked
  }

  // Someone who picks a day wants the follow.
  pickDay() {
    this.day = this.dayTarget.value
    this.ticked = this.tickTarget.checked = true
  }
}
