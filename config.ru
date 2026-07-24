require "rack"
require "rack/static"

use Rack::Static, urls: [""], root: "_site", index: "index.html"
run ->(env) { [404, {}, ["Not Found"]] }
