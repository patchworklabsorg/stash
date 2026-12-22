import { Controller } from "@hotwired/stimulus"

// Leaves the blank fields out of a GET form, so the URL of a filtered list holds only the filters
// in use and is short enough to share.
export default class extends Controller {
  dropBlanks({ formData }) {
    for (const [ name, value ] of [ ...formData.entries() ]) {
      if (value === "") formData.delete(name)
    }
  }
}
