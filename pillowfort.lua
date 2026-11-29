local urlparse = require("socket.url")
local https = require("ssl.https")
local cjson = require("cjson.safe")
local utf8 = require("utf8")
local html_entities = require("htmlEntities")
local openssl_digest = require("openssl.digest")
local basexx = require("basexx")

local item_dir = os.getenv("item_dir")
local warc_file_base = os.getenv("warc_file_base")
local item_type = nil
local item_name = nil
local item_value = nil

local url_count = 0
local tries = 0
local downloaded = {}
local addedtolist = {}
local abortgrab = false
local killgrab = false
local logged_response = false
local status_code = 0

local discovered_outlinks = {}
local discovered_items = {
  ["post"]={},
  ["user"]={},
  ["community"]={},
  ["media"]={}
}
local bad_items = {}
local ids = {}

local retry_url = false
local context = {}
local warc_digests = {}

local post_lists = {
  ["comments"]={
    ["parameter"]="pageNum",
    ["rows"]="comments",
    ["total"]="total_count",
    ["size"]=20
  },
  ["likes"]={
    ["parameter"]="p",
    ["rows"]="likes_batch",
    ["total"]="total_likes",
    ["size"]=30
  },
  ["reblogs"]={
    ["parameter"]="p",
    ["rows"]="reblog_batch",
    ["total"]="total_reblogs",
    ["size"]=30
  }
}

local item_patterns = {
  ["^https?://www%.pillowfort%.social/posts/([0-9]+)$"] = "post",
  ["^https?://www%.pillowfort%.social/posts/([0-9]+)[/%?#]"] = "post",
  ["^https?://www%.pillowfort%.social/community/([^/%?#]+)"] = "community",
  ["^https?://www%.pillowfort%.social/([^/%?#]+)"] = "user",
  ["^https?://(img[0-9]+%.pillowfort%.social/[^#]+)"] = "media",
}

abort_item = function(item)
  abortgrab = true
  if not item then
    item = item_name
  end
  if not bad_items[item] then
    io.stdout:write("Aborting item " .. item .. ".\n")
    io.stdout:flush()
    bad_items[item] = true
  end
end

kill_grab = function(item)
  io.stdout:write("Aborting crawling.\n")
  io.stdout:flush()
  killgrab = true
end

read_file = function(file)
  if file then
    local f = assert(io.open(file, "rb"))
    local body = f:read("*all")
    f:close()
    return body
  else
    return ""
  end
end

processed = function(url)
  if downloaded[url] or addedtolist[url] then
    return true
  end
  return false
end

discover_item = function(target, item)
  if item ~= item_name and not target[item] then
    target[item] = true
    return true
  end
  return false
end

percent_encode_url = function(newurl)
  return string.gsub(newurl, "(.)", function(c)
    local b = string.byte(c)
    if b < 32 or b > 126 then
      return string.format("%%%02X", b)
    end
    return c
  end)
end

find_item = function(url)
  local found = nil
  for pattern, type_ in pairs(item_patterns) do
    local value = string.match(url, pattern)
    if value then
      if type_ ~= "media" then
        value = percent_encode_url(urlparse.unescape(value))
      end
      local item = {
        ["value"]=value,
        ["type"]=type_
      }
      if type_ ~= "user" then
        return item
      end
      found = item
    end
  end
  return found
end

finish_item = function()
  if item_name then
    for _, checked in pairs(context["digests"]) do
      if checked ~= true and not warc_digests[checked] then
        error("WARC digest does not match downloaded data.")
      end
    end
  end
end

set_item = function(url)
  if ids[string.lower(url)] then
    return nil
  end
  local found = find_item(url)
  if found then
    local new_item_type = found["type"]
    local new_item_value = found["value"]
    local new_item_name = new_item_type .. ":" .. new_item_value
    if new_item_name ~= item_name then
      finish_item()
      ids = {}
      context = {
        ["entry_url"]=url,
        ["digests"]={}
      }
      item_value = new_item_value
      item_type = new_item_type
      ids[string.lower(url)] = true
      ids[string.lower(urlparse.unescape(item_value))] = true
      abortgrab = false
      tries = 0
      retry_url = false
      item_name = new_item_name
      print("Archiving item " .. item_name)
    end
  end
end

allowed = function(url, parent)
  local lower = string.lower(url)
  if ids[lower] then
    return true
  end

  if string.match(urlparse.unescape(url), "{{") then
    return false
  end

  for _, pattern in pairs({
    "^https?://www%.pillowfort%.social/avatars/index[/%?#]",
    "^https?://www%.pillowfort%.social/users[/%?#]",
    "^https?://www%.pillowfort%.social/log_in[/%?#]",
    "^https?://www%.pillowfort%.social/settings[/%?#]",
    "^https?://www%.pillowfort%.social/subscriptions/show[/%?#]",
    "^https?://www%.pillowfort%.social/flags/create[/%?#]",
    "^https?://www%.pillowfort%.social/community_flags/create[/%?#]",
    "^https?://www%.pillowfort%.social/community/[^/]+/join/?[%?#]",
    "^https?://www%.pillowfort%.social/community/[^/]+/tagged_json[/%?#]",
    "^https?://www%.pillowfort%.social/save_push_token[/%?#]",
    "^https?://www%.pillowfort%.social/reblog/[0-9]+/modal[/%?#]",
    "^https?://www%.pillowfort%.social/posts/[0-9]+/comment/[0-9]+/like/?[%?#]",
    "^https?://www%.pillowfort%.social/posts/[0-9]+/comment/?[%?#]",
    "^https?://www%.pillowfort%.social/posts/[0-9]+/like/?[%?#]",
    "^https?://www%.pillowfort%.social/posts/[0-9]+/destroy/?[%?#]",
    "^https?://www%.pillowfort%.social/[^/]+/tagged/[^/]+/json[/%?#]",
    "^https?://img[0-9]+%.pillowfort%.social/avatars/?%?$",
    "^https?://img[0-9]+%.pillowfort%.social/pf%-default%-user%.png[/%?#]",
    "^https?://firebase%.googleapis%.com/",
    "^https?://firebaseinstallations%.googleapis%.com/",
    "^https?://[^/]*googletagmanager%.com/",
    "^https?://[^/]*googleadservices%.com/",
    "^https?://[^/]*gstatic%.com/prose/",
    "^https?://[^/]*facebook%.com/sharer/",
    "^https?://[^/]*facebook%.com/2008/fbml",
    "^https?://[^/]*w3%.org/2000/svg",
    "^https?://schema%.org/"
  }) do
    if string.match(lower .. "?", pattern) then
      return false
    end
  end

  local found = find_item(url)
  if found and found["type"] == "user" then
    for _, path in pairs({
      "posts",
      "community",
      "communities",
      "assets",
      "favicon.ico",
      "pfapp.webmanifest",
      "home",
      "about",
      "donations",
      "faq",
      "privacypolicy",
      "search",
      "reblog"
    }) do
      if found["value"] == path then
        found = nil
        break
      end
    end
  end
  if found then
    local new_item = found["type"] .. ":" .. found["value"]
    if new_item ~= item_name then
      discover_item(discovered_items[found["type"]], percent_encode_url(new_item))
      return false
    end
    return true
  end

  for _, domain in pairs({"pillowfort%.social", "pillowfort%.io"}) do
    if string.match(lower .. "/", "^https?://" .. domain .. "[:/%?#]")
      or string.match(lower .. "/", "^https?://[^/%?#:]+%." .. domain .. "[:/%?#]") then
      return false
    end
  end

  discover_item(discovered_outlinks, string.match(percent_encode_url(url), "^([^%s]+)"))

  return false
end

wget.callbacks.download_child_p = function(urlpos, parent, depth, start_url_parsed, iri, verdict, reason)
  return false
end

decode_codepoint = function(newurl)
  newurl = string.gsub(
    newurl, "\\[uU]([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])",
    function(s)
      return utf8.char(tonumber(s, 16))
    end
  )
  return newurl
end

wget.callbacks.get_urls = function(file, url, is_css, iri)
  local urls = {}
  local html = nil
  local json = nil

  downloaded[url] = true

  if abortgrab or retry_url then
    return {}
  end

  local function fix_case(newurl)
    if not string.match(newurl, "^https?://[^/]") then
      return newurl
    end
    if string.match(newurl, "^https?://[^/]+$") then
      newurl = newurl .. "/"
    end
    local a, b = string.match(newurl, "^(https?://[^/]+/)(.*)$")
    return string.lower(a) .. b
  end

  local function check(newurl, body_data)
    if not newurl then
      newurl = ""
    end
    newurl = html_entities.decode(decode_codepoint(newurl))
    newurl = string.gsub(newurl, "\\/", "/")
    newurl = string.match(newurl, "^%s*(.-)%s*$")
    newurl = fix_case(newurl)
    newurl = string.gsub(newurl, " ", "%%20")
    if not string.match(newurl, "^https?://") or string.match(newurl, "[%s\\\"<>]") then
      return nil
    end
    local url = string.match(newurl, "^([^#]+)")
    local url_ = url
    while string.match(url_, "&amp;") do
      url_ = string.gsub(url_, "&amp;", "&")
    end
    local key = (body_data and "POST" or "GET") .. "\0" .. url_ .. "\0" .. (body_data or "")
    if not processed(key)
      and (body_data or not processed(url_))
      and allowed(url_) then
      local url_data = {
        url=url_,
        headers={}
      }
      local base = item_type == "user"
        and string.match(url_ .. "?", "^(https?://www%.pillowfort%.social/[^%?]+)/json/?%?")
      if item_type == "community" then
        base = string.match(url_ .. "?", "^(https?://www%.pillowfort%.social/community/[^/%?#]+)/posts/json/?%?")
      end
      local post_json = string.match(url_ .. "?", "^https?://www%.pillowfort%.social/posts/[0-9]+/json/?[%?#]")
      for list, data in pairs(post_lists) do
        if string.match(url_, "^https?://www%.pillowfort%.social/posts/[0-9]+/" .. list .. "$")
          or string.match(url_, "^https?://www%.pillowfort%.social/posts/[0-9]+/" .. list .. "%?" .. data["parameter"] .. "=[0-9]+$") then
          post_json = true
          break
        end
      end
      if post_json or base then
        url_data["headers"]["Accept"]="application/json, text/plain, */*"
        url_data["headers"]["Referer"]=base or context["entry_url"]
      end
      if body_data then
        url_data["body_data"] = body_data
        url_data["method"] = "POST"
        url_data["headers"]["Content-Type"]="application/x-www-form-urlencoded; charset=UTF-8"
      end
      table.insert(urls, url_data)
      addedtolist[key] = true
      if not body_data then
        addedtolist[url_] = true
        addedtolist[url] = true
      end
      return true
    end
  end

  local function checknewurl(newurl)
    if not newurl then
      newurl = ""
    end
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    if string.match(newurl, "^https?:////") then
      check((string.gsub(newurl, ":////", "://")))
    elseif string.match(newurl, "^https?://") then
      check(newurl)
    elseif string.match(newurl, "^https?:\\/\\?/") then
      check((string.gsub(newurl, "\\", "")))
    elseif string.match(newurl, "^\\/\\/") then
      checknewurl((string.gsub(newurl, "\\", "")))
    elseif string.match(newurl, "^//") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^\\/") then
      checknewurl((string.gsub(newurl, "\\", "")))
    elseif string.match(newurl, "^/") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^%.%./") then
      if string.match(url, "^https?://[^/]+/[^/]+/") then
        check(urlparse.absolute(url, newurl))
      else
        checknewurl(string.match(newurl, "^%.%.(/.+)$"))
      end
    elseif string.match(newurl, "^%./") then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function checknewshorturl(newurl)
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    newurl = string.gsub(newurl, " ", "%%20")
    if string.match(newurl, "^%?") then
      check(urlparse.absolute(url, newurl))
    elseif not (
      string.match(newurl, "^https?:\\?/\\?//?/?")
      or string.match(newurl, "^[/\\]")
      or string.match(newurl, "^%./")
      or string.match(newurl, "^[jJ]ava[sS]cript:")
      or string.match(newurl, "^[mM]ail[tT]o:")
      or string.match(newurl, "^vine:")
      or string.match(newurl, "^android%-app:")
      or string.match(newurl, "^ios%-app:")
      or string.match(newurl, "^data:")
      or string.match(newurl, "^irc:")
      or string.match(newurl, "^%${")
    ) then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function flatten_json(data)
    local result = ""
    for key, value in pairs(data) do
      if type(value) == "table" then
        result = result .. " " .. flatten_json(value)
      elseif type(value) == "string" then
        if key == "username"
          or key == "original_username" then
          check("https://www.pillowfort.social/" .. urlparse.escape(value))
        elseif key == "comm_name" then
          check("https://www.pillowfort.social/community/" .. urlparse.escape(value))
        end
        result = result .. " " .. value .. " \"" .. value .. "\""
      elseif key == "original_post_id" and type(value) == "number" then
        check("https://www.pillowfort.social/posts/" .. tostring(value))
      end
    end
    return result
  end

  if allowed(url) and status_code < 300 then
    if item_type == "media" then
      local base, suffix = string.match(url, "^(https?://img[0-9]+%.pillowfort%.social/posts/[^/%?#]+)_small(%.[^/%?#]+.*)$")
      if base then
        check(base .. suffix)
      end
    elseif item_type == "post" then
      html = read_file(file)
      for list, data in pairs(post_lists) do
        if string.match(url, "^https?://www%.pillowfort%.social/posts/[0-9]+/" .. list .. "$")
          or string.match(url, "^https?://www%.pillowfort%.social/posts/[0-9]+/" .. list .. "%?" .. data["parameter"] .. "=[0-9]+$") then
          json = cjson.decode(html)
          if json[data["total"]] ~= cjson.null then
            for page=1,math.ceil(json[data["total"]] / data["size"]) do
              check("https://www.pillowfort.social/posts/" .. item_value .. "/" .. list .. "?" .. data["parameter"] .. "=" .. tostring(page))
            end
          end
          if list == "reblogs" and json["reblog_batch"] ~= cjson.null then
            for _, row in ipairs(json["reblog_batch"]) do
              check("https://www.pillowfort.social/posts/" .. tostring(row["id"]))
            end
          end
          break
        end
      end
      if string.match(url .. "?", "^https?://www%.pillowfort%.social/posts/[0-9]+/json/?[%?#]") then
        json = cjson.decode(html)
      end
      if json then
        html = flatten_json(json)
        url = context["entry_url"]
      else
        check("https://www.pillowfort.social/posts/" .. item_value .. "/json/")
        for _, list in ipairs({"likes", "reblogs", "comments"}) do
          local base = "https://www.pillowfort.social/posts/" .. item_value .. "/" .. list
          check(base)
          check(base .. "?" .. post_lists[list]["parameter"] .. "=1")
        end
      end
    elseif item_type == "user" then
      html = read_file(file)
      local base = string.match(url .. "?", "^(https?://www%.pillowfort%.social/[^%?]+)/json/?%?")
      if base then
        json = cjson.decode(html)
        for _, row in ipairs(json["posts"]) do
          check("https://www.pillowfort.social/posts/" .. tostring(row["id"]))
        end
        for page=1,math.ceil(json["total_count"] / 20) do
          check(base .. "/json/?p=" .. tostring(page))
        end
        html = flatten_json(json)
        url = base
      else
        base = string.gsub(string.match(url .. "?", "^([^%?]+)%?"), "/+$", "")
        if not string.match(base, "^https?://www%.pillowfort%.social/[^/]+/tagged/[^/]+$") then
          check(base .. "/json/?p=1")
        end
        if base == context["entry_url"] then
          check(base .. "/community_posts/json/?p=1")
        end
      end
    elseif item_type == "community" then
      html = read_file(file)
      local base = string.match(url .. "?", "^(https?://www%.pillowfort%.social/community/[^/%?#]+)/posts/json/?%?")
      if base then
        json = cjson.decode(html)
        for _, row in ipairs(json) do
          check("https://www.pillowfort.social/posts/" .. tostring(row["id"]))
        end
        if #json > 0 then
          check(base .. "/posts/json?last_timestamp=" .. json[#json]["publish_at"])
        end
        html = flatten_json(json)
        url = base
      else
        base = string.gsub(string.match(url .. "?", "^([^%?]+)%?"), "/+$", "")
        if string.match(base, "^https?://www%.pillowfort%.social/community/[^/%?#]+$") then
          check(base .. "/posts/json")
        end
      end
    end

    if html then
      for quote, quoted in pairs({
        ["\""]=string.gsub(html, "&[qQ][uU][oO][tT];", "\""),
        ["'"]=string.gsub(html, "&#039;", "'")
      }) do
        for newurl in string.gmatch(quoted, "([^" .. quote .. "]+)") do
          checknewurl(newurl)
        end
        for _, attribute in pairs({"href", "src", "data-src"}) do
          for newurl in string.gmatch(html, "[^%-]" .. string.gsub(attribute, "%-", "%%-") .. "=" .. quote .. "([^" .. quote .. "]+)" .. quote) do
            checknewshorturl(newurl)
          end
        end
      end
      for newurl in string.gmatch(html, "url%(%s*(.-)%s*%)") do
        newurl = string.gsub(html_entities.decode(newurl), "^[\"'](.-)[\"']$", "%1")
        checknewurl(newurl)
        checknewshorturl(newurl)
      end
      for newurl in string.gmatch(html, "<link>(.-)</link>") do
        check(string.match(newurl, "^%s*<!%[CDATA%[(.-)%]%]>%s*$") or newurl)
      end
      html = string.gsub(html, "&gt;", ">")
      html = string.gsub(html, "&lt;", "<")
      for newurl in string.gmatch(html, ">%s*([^<%s]+)") do
        checknewurl(newurl)
      end
    end
  end

  return urls
end

wget.callbacks.dedup_response = function(url, digest)
  if context["digests"][url] then
    if digest ~= context["digests"][url] then
      error("WARC digest does not match downloaded data.")
    end
    context["digests"][url] = true
    warc_digests[digest] = true
  end
end

wget.callbacks.write_to_warc = function(url, http_stat)
  local headers = http_stat["response_headers"]["headers"]
  status_code = http_stat["statcode"]
  set_item(url["url"])

  url_count = url_count + 1
  io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
  io.stdout:flush()

  logged_response = true
  if not item_name then
    error("No item name found.")
  end

  if abortgrab then
    print("Not writing to WARC.")
    return false
  end

  if http_stat["res"] < 0 then
    return false
  end

  retry_url = true
  if not (
    status_code == 200
    or status_code == 301
    or status_code == 302
  ) then
    return false
  end

  if status_code == 200 then
    if (
      http_stat["contlen"] >= 0
      and http_stat["len"] ~= http_stat["contlen"]
    )
      or http_stat["len"] == 0 then
      return false
    end
    local expected_md5 = nil
    local expected_sha1 = nil
    if item_type == "media" then
      if string.match(url["url"], "^https?://img3%.pillowfort%.social/") then
        expected_md5 = headers["etag"] and string.match(headers["etag"][1], "^\"(.*)\"$")
        if not expected_md5 then
          return false
        end
      elseif string.match(url["url"], "^https?://img2%.pillowfort%.social/") then
        expected_sha1 = headers["x-bz-content-sha1"] and headers["x-bz-content-sha1"][1]
        if not expected_sha1 then
          return false
        end
      else
        print("Unknown media hash.")
        abort_item()
        return false
      end
    elseif item_type == "post" then
      local html = read_file(http_stat["local_file"])
      local json = nil
      local list = nil
      local rows = nil
      for name, data in pairs(post_lists) do
        if string.match(url["url"], "^https?://www%.pillowfort%.social/posts/[0-9]+/" .. name .. "$")
          or string.match(url["url"], "^https?://www%.pillowfort%.social/posts/[0-9]+/" .. name .. "%?" .. data["parameter"] .. "=[0-9]+$") then
          list = name
          json = cjson.decode(html)
          if not json then
            return false
          end
          rows = json[data["rows"]]
          if type(json[data["total"]]) ~= "number"
            and json[data["total"]] ~= cjson.null then
            return false
          end
          break
        end
      end
      if list then
        if type(rows) ~= "table"
          and (
            rows ~= cjson.null
            or (
              list ~= "likes"
              and not string.match(url["url"], "/reblogs$")
            )
          ) then
          return false
        end
      elseif string.match(url["url"] .. "?", "^https?://www%.pillowfort%.social/posts/[0-9]+/json/?[%?#]") then
        json = cjson.decode(html)
        if not json
          or json["id"] ~= tonumber(item_value) then
          return false
        end
      else
        if string.match(html, "<title>%s*Wrong Permission%s*</title>") then
          abort_item()
          return false
        end
        local post_url = string.match(html, "<meta%s+property=[\"']og:url[\"']%s+content=[\"']([^\"']+)")
          or string.match(html, "<form%s+action=[\"'](/posts/[0-9]+)/comment[\"']")
        local found = post_url and find_item(urlparse.absolute(url["url"], html_entities.decode(post_url)))
        if not string.match(html, "ng%-controller=[\"']singlePostCtrl[\"']")
          or not found
          or found["type"] ~= "post"
          or found["value"] ~= item_value then
          return false
        end
      end
    elseif item_type == "user" then
      local html = read_file(http_stat["local_file"])
      if string.match(url["url"] .. "?", "^(https?://www%.pillowfort%.social/[^%?]+)/json/?%?") then
        local json = cjson.decode(html)
        if not json
          or type(json["posts"]) ~= "table"
          or type(json["total_count"]) ~= "number" then
          return false
        end
      else
        local base = string.gsub(string.match(url["url"] .. "?", "^([^%?]+)%?"), "/+$", "")
        local og_url = string.match(html, "<meta%s+property=[\"']og:url[\"']%s+content=[\"']([^\"']+)")
        if not string.match(html, "ng%-controller=[\"']userBlogCtrl[\"']")
          or not og_url
          or urlparse.unescape(html_entities.decode(og_url)) ~= urlparse.unescape(base) then
          return false
        end
      end
    elseif item_type == "community" then
      local html = read_file(http_stat["local_file"])
      if string.match(url["url"] .. "?", "^(https?://www%.pillowfort%.social/community/[^/%?#]+)/posts/json/?%?") then
        local json = cjson.decode(html)
        if not json
          or not string.match(html, "^%s*%[") then
          return false
        end
      else
        local base = string.gsub(string.match(url["url"] .. "?", "^([^%?]+)%?"), "/+$", "")
        local og_url = string.match(html, "<meta%s+property=[\"']og:url[\"']%s+content=[\"']([^\"']+)")
        if not string.match(html, "ng%-controller=[\"']communityPostsCtrl[\"']")
          or not og_url
          or string.lower(urlparse.unescape(html_entities.decode(og_url))) ~= string.lower(urlparse.unescape(base)) then
          return false
        end
      end
    end

    local sha1 = openssl_digest.new("sha1")
    local md5 = expected_md5 and openssl_digest.new("md5")
    local file = io.open(http_stat["local_file"], "rb")
    while true do
      local data = file:read(16 * 1024 * 1024)
      if not data then
        break
      end
      sha1:update(data)
      if md5 then
        md5:update(data)
      end
    end
    file:close()
    local digest = sha1:final()
    if (
      md5
      and basexx.to_hex(md5:final()) ~= string.upper(expected_md5)
    )
      or (
        expected_sha1
        and basexx.to_hex(digest) ~= string.upper(expected_sha1)
      ) then
      print("File does not match hash.")
      return false
    end
    context["digests"][url["url"]] = "sha1:" .. basexx.to_base32(digest)
  else
    if not http_stat["newloc"] then
      return false
    end
    local newloc = urlparse.absolute(url["url"], http_stat["newloc"])
    if not string.match(newloc, "^https?://") then
      return false
    end
  end

  retry_url = false
  tries = 0
  return true
end

wget.callbacks.httploop_result = function(url, err, http_stat)
  status_code = http_stat["statcode"]
  set_item(url["url"])

  if not logged_response then
    url_count = url_count + 1
    io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
    io.stdout:flush()
    retry_url = true
  end
  logged_response = false

  if killgrab then
    return wget.actions.ABORT
  end

  if not item_name then
    error("No item name found.")
  end

  if abortgrab
    or status_code == 404
    or status_code == 410
    or status_code == 422 then
    abort_item()
    return wget.actions.EXIT
  end

  local newloc = nil
  if status_code >= 300 and status_code <= 399 then
    if http_stat["newloc"] then
      newloc = urlparse.absolute(url["url"], http_stat["newloc"])
    end
  end

  local sleep_time = 1

  if status_code == 0 or http_stat["res"] < 0 or retry_url then
    io.stdout:write("Server returned bad response. ")
    io.stdout:flush()
    tries = tries + 1
    local maxtries = 5
    if tries > maxtries then
      io.stdout:write(" Skipping.\n")
      io.stdout:flush()
      tries = 0
      abort_item()
      return wget.actions.EXIT
    end
    sleep_time = math.random(
      math.floor(math.pow(2, tries-0.5)),
      math.floor(math.pow(2, tries))
    )
    io.stdout:write("Sleeping " .. sleep_time .. " seconds.\n")
    io.stdout:flush()
    os.execute("sleep " .. sleep_time)
    return wget.actions.CONTINUE
  else
    downloaded[url["url"]] = true
  end

  os.execute("sleep " .. tostring(sleep_time))

  if newloc then
    if processed(newloc) or not allowed(newloc, url["url"]) then
      tries = 0
      return wget.actions.EXIT
    end
  end

  tries = 0

  return wget.actions.NOTHING
end

wget.callbacks.finish = function(start_time, end_time, wall_time, numurls, total_downloaded_bytes, total_download_time)
  finish_item()
  local function submit_backfeed(items, key)
    local tries = 0
    local maxtries = 5
    while tries < maxtries do
      if killgrab then
        return false
      end
      local body, code, headers, status = https.request(
        "https://legacy-api.arpa.li/backfeed/legacy/" .. key,
        items .. "\0"
      )
      if code == 200 and body ~= nil and cjson.decode(body)["status_code"] == 200 then
        io.stdout:write(string.match(body, "^(.-)%s*$") .. "\n")
        io.stdout:flush()
        return nil
      end
      io.stdout:write("Failed to submit discovered URLs." .. tostring(code) .. tostring(body) .. "\n")
      io.stdout:flush()
      os.execute("sleep " .. math.floor(math.pow(2, tries)))
      tries = tries + 1
    end
    kill_grab()
    error()
  end

  local file = io.open(item_dir .. "/" .. warc_file_base .. "_bad-items.txt", "w")
  for url, _ in pairs(bad_items) do
    file:write(url .. "\n")
  end
  file:close()
  for key, data in pairs({
    ["pillowfort-post-wotiwtvhfo5slvs6"] = discovered_items["post"],
    ["pillowfort-user-4k1l0hhu0kqbb558"] = discovered_items["user"],
    ["pillowfort-community-o5ugoa5kaicjup4f"] = discovered_items["community"],
    ["pillowfort-media-m7a4z0wyx2vp93mx"] = discovered_items["media"],
    ["urls-rf94vcw7ii69kub8"] = discovered_outlinks
  }) do
    print("queuing for", string.match(key, "^(.+)%-"))
    local items = nil
    local count = 0
    for item, _ in pairs(data) do
      print("found item", item)
      if items == nil then
        items = item
      else
        items = items .. "\0" .. item
      end
      count = count + 1
      if count == 1000 then
        submit_backfeed(items, key)
        items = nil
        count = 0
      end
    end
    if items ~= nil then
      submit_backfeed(items, key)
    end
  end
end

wget.callbacks.before_exit = function(exit_status, exit_status_string)
  if killgrab then
    return wget.exits.IO_FAIL
  end
  if abortgrab then
    abort_item()
  end
  return exit_status
end
