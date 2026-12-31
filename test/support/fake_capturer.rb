# Capturers for the job tests. None of them touches the network or a tool.
module FakeCapturer
  # Writes one small text file and returns it as the original.
  class Writes < Capturers::Base
    def call
      log("fake: writing one file")
      ::File.write(path("hello.txt"), "hello from #{url}\n")
      [ output("original", "hello.txt", content_type: "text/plain") ]
    end
  end

  # Logs what a tool can print (a branch name in latin-1, a NUL byte), and a binary string, as
  # Net::HTTP gives a header value.
  class LogsBadBytes < Writes
    def call
      log("* caf\xE9\n")
      log("a\0b")
      log("text/\u00e9".b)
      super
    end
  end

  # Writes the three files of a page capture.
  class Page < Capturers::Base
    def call
      { "original" => "page.mhtml", "screenshot" => "page.png", "rendition" => "page.pdf" }.map do |role, name|
        ::File.write(path(name), "#{role} of #{url}")
        output(role, name, content_type: "application/octet-stream")
      end
    end
  end

  # A page capture that also has the visible text.
  class PageWithText < Page
    def call
      ::File.write(path("page.txt"), "The text of #{url}")
      super << output("metadata", "page.txt", content_type: "text/plain")
    end
  end

  # A page that answered 404: the files are written, and the error carries them.
  class ErrorPage < PageWithText
    def call
      files = super
      raise Capturers.http_error(404, "the page answered HTTP 404").tap { |error| error.outputs = files }
    end
  end

  # A page capture with the text that the test sets.
  class PageSays < Page
    class << self
      attr_accessor :text
    end

    def call
      return super if self.class.text.nil?

      ::File.write(path("page.txt"), self.class.text)
      super << output("metadata", "page.txt", content_type: "text/plain")
    end
  end

  # A git capture: one file, and the commit that it holds.
  class Commit < Writes
    def archive_facts = { revision: "b" * 40, history: "continues" }
  end

  class Skips < Capturers::Base
    def call
      raise Capturers::Skip, "does not apply"
    end
  end

  class Fails < Capturers::Base
    def call
      raise Capturers::ToolFailed, "the tool said no"
    end
  end

  class Explodes < Capturers::Base
    def call
      raise ArgumentError, "a bug"
    end
  end

  class Private < Capturers::Base
    def call
      raise Capturers::NotPublic, "ask the owner"
    end
  end

  # Asks the capture's egress proxy for a private host, as a tool would, then fails the way a
  # tool reports a refused tunnel. The proxy runs on 127.0.0.1 and refuses before any lookup
  # leaves the machine (FakeDns answers intranet.example).
  class RefusedThenFails < Capturers::Base
    def call
      socket = TCPSocket.new("127.0.0.1", Capturers::EgressProxy.current.port)
      socket.write("CONNECT intranet.example:443 HTTP/1.1\r\nHost: intranet.example:443\r\n\r\n")
      socket.close_write
      socket.read
      socket.close
      raise Capturers::ToolFailed, "the tunnel failed"
    end
  end

  # An error page that also asks for a private host.
  class ErrorPageAfterRefusal < ErrorPage
    def call
      RefusedThenFails.new(capture, workdir).call
    rescue Capturers::ToolFailed
      super
    end
  end

  # Runs the block with Capturers::Router.capturer_for answering the given class for every method.
  def with_capturer(klass, &)
    stub_method(Capturers::Router, :capturer_for, ->(_method) { klass }, &)
  end
end
