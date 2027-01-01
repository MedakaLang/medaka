# http

HTTP/1.1 messages as bytes: parsing requests and responses, and building
responses.

Import it in either form:

```
import http                          -- Http.parseRequest
import http.{Request, parseRequest}  -- parseRequest
```

Use it with `net` or `net_async`, which move the bytes. `parseRequest` turns
what a server has read into a `Request`, and `serializeResponse` turns a
`Response` into what it writes back. Nothing here opens a connection, sends
a request or speaks TLS.

A request must be a complete HTTP/1.1 message with an origin-form
target. Header fields keep their received order and duplicates, bodies
stay raw bytes with any chunked coding removed, and whether the
connection stays open is reported as a `Bool`.

Each limit on a size or a count is an exported `max*` value with a
matching `check*` function, so a caller can test a limit without building
a request that reaches it.

## Resource limits

### `maxRequestBytes`

```
maxRequestBytes : Int
```

The ceiling on one raw request, request line and framing bytes included.

```medaka
> maxRequestBytes
6291456
```

[Source of `maxRequestBytes`](../../stdlib/http.mdk#L43)

### `maxHeaderBytes`

```
maxHeaderBytes : Int
```

The ceiling on the combined header and trailer sections of one request or
response.

[Source of `maxHeaderBytes`](../../stdlib/http.mdk#L49)

### `maxBodyBytes`

```
maxBodyBytes : Int
```

The ceiling on one decoded body, after chunked transfer coding is removed.

[Source of `maxBodyBytes`](../../stdlib/http.mdk#L54)

### `maxRequestLineBytes`

```
maxRequestLineBytes : Int
```

The ceiling on one request line.

[Source of `maxRequestLineBytes`](../../stdlib/http.mdk#L59)

### `maxResponseStatusLineBytes`

```
maxResponseStatusLineBytes : Int
```

The ceiling on one response status line.

[Source of `maxResponseStatusLineBytes`](../../stdlib/http.mdk#L64)

### `maxResponseChunkBytes`

```
maxResponseChunkBytes : Int
```

The ceiling on one response chunk's declared size.

[Source of `maxResponseChunkBytes`](../../stdlib/http.mdk#L69)

### `maxHeaderFields`

```
maxHeaderFields : Int
```

The ceiling on the number of header fields in one request or response.

[Source of `maxHeaderFields`](../../stdlib/http.mdk#L74)

### `maxTrailerFields`

```
maxTrailerFields : Int
```

The ceiling on the number of trailer fields in one request.

[Source of `maxTrailerFields`](../../stdlib/http.mdk#L79)

### `maxChunks`

```
maxChunks : Int
```

The ceiling on the number of chunks in one chunked body.

[Source of `maxChunks`](../../stdlib/http.mdk#L84)

### `maxJsonBodyBytes`

```
maxJsonBodyBytes : Int
```

The ceiling on a body decoded as JSON by `decodeRequestBody`.

[Source of `maxJsonBodyBytes`](../../stdlib/http.mdk#L89)

### `maxTextBodyBytes`

```
maxTextBodyBytes : Int
```

The ceiling on a body decoded as text by `decodeRequestBody`.

[Source of `maxTextBodyBytes`](../../stdlib/http.mdk#L94)

### `maxRawBodyBytes`

```
maxRawBodyBytes : Int
```

The ceiling on a body kept as raw bytes by `decodeRequestBody`.

[Source of `maxRawBodyBytes`](../../stdlib/http.mdk#L99)

### `checkRequestBytes`

```
checkRequestBytes : Int -> Result String Unit
checkRequestBytes size
```

Types: [`Result`](core.md#result)

`Ok` when `size` is within `maxRequestBytes`, `Err` with the
diagnostic parsing reports otherwise.

```medaka
> isOk (checkRequestBytes maxRequestBytes)
True
```

[Source of `checkRequestBytes`](../../stdlib/http.mdk#L108)

### `checkHeaderBytes`

```
checkHeaderBytes : Int -> Result String Unit
checkHeaderBytes size
```

Types: [`Result`](core.md#result)

`Ok` when `size` is within `maxHeaderBytes`, `Err` with the
diagnostic parsing reports otherwise.

[Source of `checkHeaderBytes`](../../stdlib/http.mdk#L118)

### `checkBodyBytes`

```
checkBodyBytes : Int -> Result String Unit
checkBodyBytes size
```

Types: [`Result`](core.md#result)

`Ok` when `size` is within `maxBodyBytes`, `Err` with the diagnostic
parsing reports otherwise.

```medaka
> checkBodyBytes 6000000
Err "http: decoded body exceeds 5242880-byte resource limit"
```

[Source of `checkBodyBytes`](../../stdlib/http.mdk#L132)

### `checkRequestLineBytes`

```
checkRequestLineBytes : Int -> Result String Unit
checkRequestLineBytes size
```

Types: [`Result`](core.md#result)

`Ok` when `size` is within `maxRequestLineBytes`, `Err` with the
diagnostic parsing reports otherwise.

[Source of `checkRequestLineBytes`](../../stdlib/http.mdk#L142)

### `checkResponseStatusLineBytes`

```
checkResponseStatusLineBytes : Int -> Result String Unit
checkResponseStatusLineBytes size
```

Types: [`Result`](core.md#result)

`Ok` when `size` is within `maxResponseStatusLineBytes`, `Err` with
the diagnostic parsing reports otherwise.

[Source of `checkResponseStatusLineBytes`](../../stdlib/http.mdk#L152)

### `checkResponseChunkBytes`

```
checkResponseChunkBytes : Int -> Result String Unit
checkResponseChunkBytes size
```

Types: [`Result`](core.md#result)

`Ok` when `size` is within `maxResponseChunkBytes`, `Err` with the
diagnostic parsing reports otherwise.

[Source of `checkResponseChunkBytes`](../../stdlib/http.mdk#L162)

### `checkHeaderFields`

```
checkHeaderFields : Int -> Result String Unit
checkHeaderFields count
```

Types: [`Result`](core.md#result)

`Ok` when `count` is within `maxHeaderFields`, `Err` with the
diagnostic parsing reports otherwise.

[Source of `checkHeaderFields`](../../stdlib/http.mdk#L172)

### `checkTrailerFields`

```
checkTrailerFields : Int -> Result String Unit
checkTrailerFields count
```

Types: [`Result`](core.md#result)

`Ok` when `count` is within `maxTrailerFields`, `Err` with the
diagnostic parsing reports otherwise.

[Source of `checkTrailerFields`](../../stdlib/http.mdk#L182)

### `checkChunks`

```
checkChunks : Int -> Result String Unit
checkChunks count
```

Types: [`Result`](core.md#result)

`Ok` when `count` is within `maxChunks`, `Err` with the diagnostic
parsing reports otherwise.

[Source of `checkChunks`](../../stdlib/http.mdk#L192)

### `checkJsonBodyBytes`

```
checkJsonBodyBytes : Int -> Result String Unit
checkJsonBodyBytes size
```

Types: [`Result`](core.md#result)

`Ok` when `size` is within `maxJsonBodyBytes`, `Err` with the diagnostic
`decodeRequestBody` reports otherwise.

```medaka
> isErr (checkJsonBodyBytes (maxJsonBodyBytes + 1))
True
```

[Source of `checkJsonBodyBytes`](../../stdlib/http.mdk#L205)

### `checkTextBodyBytes`

```
checkTextBodyBytes : Int -> Result String Unit
checkTextBodyBytes size
```

Types: [`Result`](core.md#result)

`Ok` when `size` is within `maxTextBodyBytes`, `Err` with the diagnostic
`decodeRequestBody` reports otherwise.

[Source of `checkTextBodyBytes`](../../stdlib/http.mdk#L215)

### `checkRawBodyBytes`

```
checkRawBodyBytes : Int -> Result String Unit
checkRawBodyBytes size
```

Types: [`Result`](core.md#result)

`Ok` when `size` is within `maxRawBodyBytes`, `Err` with the diagnostic
`decodeRequestBody` reports otherwise.

[Source of `checkRawBodyBytes`](../../stdlib/http.mdk#L225)

## Requests

### `Header`

```
data Header  -- abstract: the constructors are not exported
```

One header or trailer field: a name and a value. The name is lowercase
ASCII; the value is raw bytes with surrounding whitespace removed.

[Source of `Header`](../../stdlib/http.mdk#L237)

### `Request`

```
data Request  -- abstract: the constructors are not exported
```

A framed HTTP/1.1 request. Values come only from the parsers in this
module; the `request*` accessors read its parts.

[Source of `Request`](../../stdlib/http.mdk#L241)

### `ParseFailure`

```
data ParseFailure
  = Malformed String
  | ResourceExcess String
```

Why framing failed. `Malformed` is a message the grammar rejects;
`ResourceExcess` is one that exceeds a `max*` ceiling. A server answers
the first with 400 and the second with 413. Both carry the diagnostic.

[Source of `ParseFailure`](../../stdlib/http.mdk#L252)

### `parseFailureMessage`

```
parseFailureMessage : ParseFailure -> String
```

Types: [`ParseFailure`](#parsefailure)

The diagnostic a framing failure carries, whichever class it is.

[Source of `parseFailureMessage`](../../stdlib/http.mdk#L276)

### `headerName`

```
headerName : Header -> String
```

Types: [`Header`](#header)

The field's name, in lowercase ASCII.

[Source of `headerName`](../../stdlib/http.mdk#L282)

### `headerValue`

```
headerValue : Header -> Bytes
```

Types: [`Header`](#header), [`Bytes`](bytes.md#bytes-1)

The field's value bytes, with surrounding whitespace removed.

[Source of `headerValue`](../../stdlib/http.mdk#L287)

### `requestMethod`

```
requestMethod : Request -> String
```

Types: [`Request`](#request)

The request method token, exactly as it was received.

[Source of `requestMethod`](../../stdlib/http.mdk#L292)

### `requestTarget`

```
requestTarget : Request -> String
```

Types: [`Request`](#request)

The request target, still percent-encoded. `parseTargetQuery` splits and
decodes it.

```medaka
> map requestTarget
>     (parseRequest (encodeUtf8 "GET /a%20b?page=2 HTTP/1.1\r\nHost: example.org\r\n\r\n"))
Ok "/a%20b?page=2"
```

[Source of `requestTarget`](../../stdlib/http.mdk#L302)

### `requestHeaders`

```
requestHeaders : Request -> List Header
```

Types: [`Request`](#request), [`Header`](#header)

The header fields in received order, duplicates retained.

Names are in lowercase, so a field is found by its lowercase name:

```medaka
import bytes.{decodeUtf8}
import http.{Request, headerName, headerValue, requestHeaders}

userAgent : Request -> Option String
userAgent request = do
  header <- find (h => headerName h == "user-agent") (requestHeaders request)
  decodeUtf8 (headerValue header)
```

[Source of `requestHeaders`](../../stdlib/http.mdk#L319)

### `requestTrailers`

```
requestTrailers : Request -> List Header
```

Types: [`Request`](#request), [`Header`](#header)

The trailer fields in received order, empty for a request whose body was
not chunked.

[Source of `requestTrailers`](../../stdlib/http.mdk#L325)

### `requestBody`

```
requestBody : Request -> Bytes
```

Types: [`Request`](#request), [`Bytes`](bytes.md#bytes-1)

The body, with any chunked transfer coding removed. Empty for a request
without a body.

```medaka
> map (r => decodeUtf8 (requestBody r))
>     (parseRequest (encodeUtf8 "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\n\r\nhi"))
Ok (Some "hi")
```

[Source of `requestBody`](../../stdlib/http.mdk#L335)

### `requestBodyLength`

```
requestBodyLength : Request -> Int
```

Types: [`Request`](#request)

The byte length of the decoded body.

[Source of `requestBodyLength`](../../stdlib/http.mdk#L340)

### `requestKeepAlive`

```
requestKeepAlive : Request -> Bool
```

Types: [`Request`](#request)

Whether the connection stays open after this request. `False` when a
`Connection` field lists `"close"`, otherwise `True`.

```medaka
> map requestKeepAlive
>     (parseRequest (encodeUtf8 "GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n"))
Ok False
```

[Source of `requestKeepAlive`](../../stdlib/http.mdk#L350)

### `isTokenByte`

```
isTokenByte : Int -> Bool
isTokenByte byte
```

Whether `byte` is one of the ASCII bytes HTTP allows in a token, such as
a method or a field name.

```medaka
> (isTokenByte (charCode '-'), isTokenByte (charCode ':'))
(True, False)
```

[Source of `isTokenByte`](../../stdlib/http.mdk#L378)

### `findByte`

```
findByte : Bytes -> Int -> Int -> Int -> Option Int
findByte value pos end wanted
```

Types: [`Bytes`](bytes.md#bytes-1), [`Option`](core.md#option)

The index of the first `wanted` in `value[pos, end)`, or `None`. No
byte at or past `end` is read.

```medaka
> findByte (encodeUtf8 "Host: a") 0 7 (charCode ':')
Some 4
```

[Source of `findByte`](../../stdlib/http.mdk#L486)

### `trimLeftOws`

```
trimLeftOws : Bytes -> Int -> Int -> Int
trimLeftOws value pos end
```

Types: [`Bytes`](bytes.md#bytes-1)

The index of the first byte in `value[pos, end)` that is not a space or
a tab, or `end` when they all are.

[Source of `trimLeftOws`](../../stdlib/http.mdk#L574)

### `trimRightOws`

```
trimRightOws : Bytes -> Int -> Int -> Int
trimRightOws value start end
```

Types: [`Bytes`](bytes.md#bytes-1)

The index one past the last byte in `value[start, end)` that is not a
space or a tab, or `start` when they all are.

[Source of `trimRightOws`](../../stdlib/http.mdk#L586)

### `parseFields`

```
parseFields : Bytes -> Int -> Bool -> Result ParseFailure (List Header, Int)
parseFields input pos trailer
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`ParseFailure`](#parsefailure), [`Header`](#header)

The fields of the header or trailer section starting at `pos`, and the
offset just past the blank line that ends it.

Names are lowercased, values lose their surrounding whitespace, and order
and duplicates are kept. When `trailer` is `True`, the fields that may
not appear in a trailer (`Content-Length`, `Transfer-Encoding`,
`Trailer`, `Host`, `Connection`) are rejected.

```medaka
> map (mapFirst (map headerName))
>     (toOption (parseFields (encodeUtf8 "Host: a\r\nAccept: */*\r\n\r\nbody") 0 False))
Some (["host", "accept"], 24)
```

[Source of `parseFields`](../../stdlib/http.mdk#L697)

### `hexDigit`

```
hexDigit : Int -> Option Int
hexDigit byte
```

Types: [`Option`](core.md#option)

The value of one ASCII hexadecimal digit, or `None` when `byte` is not
one. Both letter cases are accepted.

```medaka
> (hexDigit (charCode 'f'), hexDigit (charCode 'g'))
(Some 15, None)
```

[Source of `hexDigit`](../../stdlib/http.mdk#L993)

### `skipOws`

```
skipOws : Bytes -> Int -> Int -> Int
skipOws value pos end
```

Types: [`Bytes`](bytes.md#bytes-1)

The index of the first byte in `value[pos, end)` that is not a space or
a tab, or `end` when they all are. The same as `trimLeftOws`.

[Source of `skipOws`](../../stdlib/http.mdk#L1023)

### `parseChunked`

```
parseChunked : Bytes -> Int -> Result ParseFailure (Bytes, List Header, Int)
parseChunked input pos
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`ParseFailure`](#parsefailure), [`Header`](#header)

The decoded bytes of the chunked body starting at `pos`, its trailer
fields, and the offset just past the trailer section.

Chunk size, chunk count, decoded body size, trailer count, and trailer
section size are each checked against their `max*` ceiling.

```medaka
> map ((body, _, end) => (decodeUtf8 body, end))
>     (toOption (parseChunked (encodeUtf8 "5\r\nhello\r\n0\r\n\r\n") 0))
Some (Some "hello", 15)
```

[Source of `parseChunked`](../../stdlib/http.mdk#L1140)

### `parseRequestClassified`

```
parseRequestClassified : Bytes -> Result ParseFailure Request
parseRequestClassified input
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`ParseFailure`](#parsefailure), [`Request`](#request)

The request framed by a buffer that holds exactly one complete request,
or the failure with its class. Bytes after the request are an error.

The class decides the status a server answers with:

```medaka
import bytes.{Bytes}
import http.{ParseFailure(..), parseRequestClassified}

statusFor : Bytes -> Int
statusFor input = match parseRequestClassified input
  Ok _ => 200
  Err (Malformed _) => 400
  Err (ResourceExcess _) => 413
```

[Source of `parseRequestClassified`](../../stdlib/http.mdk#L1426)

## Incremental framing

### `Frame`

```
data Frame
  = NeedMore
  | FramedAt Int
  | FrameFailed ParseFailure
```

Types: [`ParseFailure`](#parsefailure)

The verdict of a scan. `NeedMore` means more bytes could still
complete the request. `FramedAt n` means a complete request ends at
that offset, where the next one begins. `FrameFailed` means no further byte
can help.

[Source of `Frame`](../../stdlib/http.mdk#L1436)

### `Scan`

```
data Scan  -- abstract: the constructors are not exported
```

The progress of a scan over a buffer that is still growing.

Begin with `scanStart`, pass the state to `scanRequestBoundaryFrom`
or `scanRequestBoundaryWithin` with the same `start` and a buffer that
has only grown at its end, and keep the returned state for the next read.
A state describes one buffer prefix: for a different buffer, a different
`start`, or the next request, begin again from `scanStart`. Starting
over reaches the same verdict as resuming; it only rescans.

[Source of `Scan`](../../stdlib/http.mdk#L1451)

### `scanStart`

```
scanStart : Scan
```

Types: [`Scan`](#scan)

A scan that has read nothing.

[Source of `scanStart`](../../stdlib/http.mdk#L1454)

### `scanInHeaders`

```
scanInHeaders : Scan -> Bool
```

Types: [`Scan`](#scan)

Whether the scan is still inside the request line or the header fields.

`False` once the blank line ending the header section has been read,
including for a scan that has framed a whole request.

```medaka
> scanInHeaders
>     (snd (scanRequestBoundaryFrom (encodeUtf8 "GET / HTTP/1.1\r\nHo") 0 scanStart))
True
```

[Source of `scanInHeaders`](../../stdlib/http.mdk#L1466)

### `scanBodyRemaining`

```
scanBodyRemaining : Scan -> Int -> Option Int
scanBodyRemaining _ avail
```

Types: [`Scan`](#scan), [`Option`](core.md#option)

How many bytes beyond the first `avail` the request still needs, or
`None` when that is not yet known.

It is known once the header section has fixed where the body ends: a
`Content-Length` body or no body at all. While the scan is still in the
header section, and for a chunked body, which declares its length one
chunk at a time, the answer is `None`.

Here 49 bytes have arrived, and the last two are the start of the body:

```medaka
> scanBodyRemaining
>     (snd
>       (scanRequestBoundaryFrom
>         (encodeUtf8 "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhe")
>         0
>         scanStart))
>     49
Some 3
```

[Source of `scanBodyRemaining`](../../stdlib/http.mdk#L1490)

### `scanRequestBoundaryWithin`

```
scanRequestBoundaryWithin : MutBytes -> Int -> Int -> Scan -> (Frame, Scan)
scanRequestBoundaryWithin input avail start scan
```

Types: [`MutBytes`](mut_bytes.md#mutbytes), [`Scan`](#scan), [`Frame`](#frame)

The end of the first complete request at or after `start` within the
first `avail` bytes of `input`, resumed from a prior scan state, together
with the state to resume from next time.

Bytes at or past `avail` are never read, so a caller can scan a buffer
that is only partly filled. A pending request already larger than
`maxRequestBytes` is reported as `FrameFailed` rather than
`NeedMore`. An `avail` outside the buffer, or a `start` outside
`[0, avail]`, fails as `Malformed` and leaves the state unchanged.
A resumed scan costs time proportional to the bytes that arrived since the
state was produced.

`input` is a buffer still being written, such as the block
`byte_builder.partsUnsafe` hands out, and it is read in place: nothing the
scan keeps refers to it.

[Source of `scanRequestBoundaryWithin`](../../stdlib/http.mdk#L1520)

### `scanRequestBoundaryFrom`

```
scanRequestBoundaryFrom : Bytes -> Int -> Scan -> (Frame, Scan)
scanRequestBoundaryFrom input start scan
```

Types: [`Bytes`](bytes.md#bytes-1), [`Scan`](#scan), [`Frame`](#frame)

`scanRequestBoundaryWithin` over every byte of `input`.

A server reads until the request is whole, and passes the scan from one read
to the next:

```medaka
import bytes as B
import bytes.{Bytes}
import http.{Frame(..), Scan, parseFailureMessage, scanRequestBoundaryFrom}
import net as Net
import net.{Connection}

-- The bytes of the first request, and how many of them it takes.
readRequest : Connection h ->
  Bytes ->
  Scan ->
  <Net h> Result String (Bytes, Int)
readRequest conn sofar scan = match scanRequestBoundaryFrom sofar 0 scan
  (FramedAt end, _) => Ok (sofar, end)
  (FrameFailed failure, _) => Err (parseFailureMessage failure)
  (NeedMore, next) => match Net.recv conn 65536
    Err e => Err (display e)
    Ok more =>
      if B.isEmpty more then
        Err "the client closed the connection"
      else
        readRequest conn (sofar ++ more) next
```

[Source of `scanRequestBoundaryFrom`](../../stdlib/http.mdk#L1577)

### `scanRequestBoundary`

```
scanRequestBoundary : Bytes -> Int -> Frame
scanRequestBoundary input start
```

Types: [`Bytes`](bytes.md#bytes-1), [`Frame`](#frame)

The verdict of `scanRequestBoundaryFrom` started from `scanStart`,
without the state.

A client can send a second request before it has the answer to the first.
The boundary says where one ends:

```medaka
> match scanRequestBoundary (encodeUtf8 "GET / HTTP/1.1\r\nHost: a\r\n\r\nGET /b") 0
>     FramedAt end => end
>     _ => 0
27
```

[Source of `scanRequestBoundary`](../../stdlib/http.mdk#L1592)

### `parseRequestAt`

```
parseRequestAt : MutBytes -> Int -> Int -> Result ParseFailure Request
parseRequestAt input start end
```

Types: [`MutBytes`](mut_bytes.md#mutbytes), [`Result`](core.md#result), [`ParseFailure`](#parsefailure), [`Request`](#request)

The request framed by `input[start, end)`, parsed as
`parseRequestClassified` parses a copy of that slice on its own. Bounds
outside the buffer fail as `Malformed`.

[Source of `parseRequestAt`](../../stdlib/http.mdk#L1600)

### `parseRequest`

```
parseRequest : Bytes -> Result String Request
parseRequest input
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`Request`](#request)

`parseRequestClassified` with the failure reduced to its diagnostic.
Use the classified form to tell a 400 from a 413.

```medaka
> map requestMethod
>     (parseRequest (encodeUtf8 "GET / HTTP/1.1\r\nHost: example.org\r\n\r\n"))
Ok "GET"
> map requestMethod (parseRequest (encodeUtf8 "GET / HTTP/1.1\r\n\r\n"))
Err "http: HTTP/1.1 requires exactly one Host field"
```

[Source of `parseRequest`](../../stdlib/http.mdk#L1616)

## Response parsing

### `ParsedResponse`

```
data ParsedResponse  -- abstract: the constructors are not exported
```

A parsed HTTP/1.0 or HTTP/1.1 response.

Fields and trailers keep their received order and duplicates; the body
has any chunked transfer coding removed. Values come only from
`parseResponseClassified` and `parseResponse`.

[Source of `ParsedResponse`](../../stdlib/http.mdk#L1629)

### `parsedResponseStatus`

```
parsedResponseStatus : ParsedResponse -> Int
```

Types: [`ParsedResponse`](#parsedresponse)

The status code.

[Source of `parsedResponseStatus`](../../stdlib/http.mdk#L1633)

### `parsedResponseReason`

```
parsedResponseReason : ParsedResponse -> String
```

Types: [`ParsedResponse`](#parsedresponse)

The reason phrase as received, read as UTF-8: a byte sequence that is not
UTF-8 reads back as U+FFFD.

```medaka
> map parsedResponseReason
>     (parseResponse (encodeUtf8 "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"))
Ok "Not Found"
```

[Source of `parsedResponseReason`](../../stdlib/http.mdk#L1643)

### `parsedResponseHeaders`

```
parsedResponseHeaders : ParsedResponse -> List Header
```

Types: [`ParsedResponse`](#parsedresponse), [`Header`](#header)

The header fields in received order, duplicates retained.

[Source of `parsedResponseHeaders`](../../stdlib/http.mdk#L1648)

### `parsedResponseTrailers`

```
parsedResponseTrailers : ParsedResponse -> List Header
```

Types: [`ParsedResponse`](#parsedresponse), [`Header`](#header)

The trailer fields in received order, empty for a body that was not
chunked.

[Source of `parsedResponseTrailers`](../../stdlib/http.mdk#L1654)

### `parsedResponseBody`

```
parsedResponseBody : ParsedResponse -> Bytes
```

Types: [`ParsedResponse`](#parsedresponse), [`Bytes`](bytes.md#bytes-1)

The body, with any chunked transfer coding removed.

```medaka
> map (r => decodeUtf8 (parsedResponseBody r))
>     (parseResponse (encodeUtf8 "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi"))
Ok (Some "hi")
```

[Source of `parsedResponseBody`](../../stdlib/http.mdk#L1663)

### `parsedResponseBodyLength`

```
parsedResponseBodyLength : ParsedResponse -> Int
```

Types: [`ParsedResponse`](#parsedresponse)

The byte length of the decoded body.

[Source of `parsedResponseBodyLength`](../../stdlib/http.mdk#L1668)

### `parseResponseClassified`

```
parseResponseClassified : Bytes -> Result ParseFailure ParsedResponse
parseResponseClassified input
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`ParseFailure`](#parsefailure), [`ParsedResponse`](#parsedresponse)

The response framed by a buffer that holds exactly one complete
response, or the failure with its class.

The status line, fields, chunks, decoded body, and trailers are each
bounded by their `max*` ceiling. A response with neither a
`Content-Length` nor a chunked `Transfer-Encoding` runs to the end of the
buffer, unless its status code (1xx, 204, or 304) forbids a body.

[Source of `parseResponseClassified`](../../stdlib/http.mdk#L1986)

### `parseResponse`

```
parseResponse : Bytes -> Result String ParsedResponse
parseResponse input
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`ParsedResponse`](#parsedresponse)

`parseResponseClassified` with the failure reduced to its diagnostic.

```medaka
> isErr (parseResponse (encodeUtf8 ""))
True
```

[Source of `parseResponse`](../../stdlib/http.mdk#L2019)

### `responseBoundaryWithin`

```
responseBoundaryWithin : MutBytes -> Int -> Option Int
responseBoundaryWithin input avail
```

Types: [`MutBytes`](mut_bytes.md#mutbytes), [`Option`](core.md#option)

The offset just past the first complete response in `input[0, avail)`,
or `None` when that prefix is incomplete, malformed, or a response that
ends only when the connection closes.

Bytes at or past `avail` are never read. The offset is less than `avail`
when another message follows the response. An `avail` outside the buffer
answers `None`.

`input` is a buffer still being written, such as the block
`byte_builder.partsUnsafe` hands out, and it is read in place, so a
response whose header declares its length costs the header, not the body.

```medaka
> responseBoundaryWithin (MB.thaw (encodeUtf8 "HTTP/1.1 204 No Content\r\n\r\nX")) 27
Some 27
```

[Source of `responseBoundaryWithin`](../../stdlib/http.mdk#L2106)

### `responseBoundary`

```
responseBoundary : Bytes -> Option Int
responseBoundary input
```

Types: [`Bytes`](bytes.md#bytes-1), [`Option`](core.md#option)

`responseBoundaryWithin` over all bytes in `input`.

```medaka
> responseBoundary
>     (encodeUtf8 "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhiHTTP/1.1 ")
Some 40
```

[Source of `responseBoundary`](../../stdlib/http.mdk#L2123)

## Response building

### `Response`

```
data Response  -- abstract: the constructors are not exported
```

A response ready to serialize. Values come only from `makeResponse`,
which checks the status, the reason phrase, and the fields.

[Source of `Response`](../../stdlib/http.mdk#L2131)

### `makeHeader`

```
makeHeader : String -> Bytes -> Result String Header
makeHeader name value
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`Header`](#header)

A response field with `name` lowercased, or `Err` when `name` is not a
token or `value` is not printable ASCII. Control bytes, CR and LF among
them, are rejected, so a field cannot split the response.

```medaka
> map headerName (makeHeader "Content-Type" (encodeUtf8 "text/html"))
Ok "content-type"
> isErr (makeHeader "X-Name" (encodeUtf8 "a\r\nSet-Cookie: b=1"))
True
```

[Source of `makeHeader`](../../stdlib/http.mdk#L2149)

### `makeResponse`

```
makeResponse : Int -> String -> List Header -> Bytes -> Result String Response
makeResponse status reason headers body
```

Types: [`Header`](#header), [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`Response`](#response)

A response with the given status, reason phrase, fields, and body, or
`Err` when one of them is invalid.

`status` must be from 100 to 599 and `reason` printable ASCII.
`headers` may not include
`Content-Length` or `Transfer-Encoding`; `serializeResponse` writes the
framing itself.

```medaka
import bytes.{encodeUtf8}
import http.{Response, makeHeader, makeResponse}

htmlPage : String -> Result String Response
htmlPage body = do
  kind <- makeHeader "Content-Type" (encodeUtf8 "text/html; charset=utf-8")
  makeResponse 200 "OK" [kind] (encodeUtf8 body)
```

[Source of `makeResponse`](../../stdlib/http.mdk#L2188)

### `responseStatus`

```
responseStatus : Response -> Int
```

Types: [`Response`](#response)

The status code.

[Source of `responseStatus`](../../stdlib/http.mdk#L2201)

### `responseHeaders`

```
responseHeaders : Response -> List Header
```

Types: [`Response`](#response), [`Header`](#header)

The fields given to `makeResponse`, in that order. The `Content-Length`
that `serializeResponse` adds is not among them.

[Source of `responseHeaders`](../../stdlib/http.mdk#L2207)

### `responseBody`

```
responseBody : Response -> Bytes
```

Types: [`Response`](#response), [`Bytes`](bytes.md#bytes-1)

The body bytes.

[Source of `responseBody`](../../stdlib/http.mdk#L2212)

### `responseReason`

```
responseReason : Response -> String
```

Types: [`Response`](#response)

The reason phrase, as given to `makeResponse`.

[Source of `responseReason`](../../stdlib/http.mdk#L2217)

### `serializeResponse`

```
serializeResponse : Response -> Bytes
```

Types: [`Response`](#response), [`Bytes`](bytes.md#bytes-1)

The bytes of the response as an HTTP/1.1 message: the status line, the
fields in their given order, one `content-length` field, a blank line,
and the body.

```medaka
> map (r => decodeUtf8 (serializeResponse r)) (makeResponse 200 "OK" [] (encodeUtf8 "hi"))
Ok (Some "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nhi")
```

[Source of `serializeResponse`](../../stdlib/http.mdk#L2239)

## Targets, media types, and bodies

### `MediaType`

```
data MediaType  -- abstract: the constructors are not exported
```

A media type reduced to its type and subtype, both lowercased.
Parameters are checked by `parseMediaType` and then dropped.

[Source of `MediaType`](../../stdlib/http.mdk#L2259)

### `DecodedBody`

```
data DecodedBody
  = JsonBody MediaType Json
  | TextBody MediaType String
  | RawBody MediaType Bytes
```

Types: [`MediaType`](#mediatype), [`Json`](json.md#json-1), [`Bytes`](bytes.md#bytes-1)

A request body decoded by its media type. An `application/json` body is
parsed as JSON, a `text/*` body is decoded as UTF-8 text, and every other
type keeps its bytes.

[Source of `DecodedBody`](../../stdlib/http.mdk#L2264)

### `QueryParam`

```
data QueryParam
  = QueryParam String String
```

One query parameter: its name and its decoded value, `""` when the
query gave it none.

[Source of `QueryParam`](../../stdlib/http.mdk#L2271)

### `parseTargetQuery`

```
parseTargetQuery : Request -> Result String (String, List QueryParam)
```

Types: [`Request`](#request), [`Result`](core.md#result), [`QueryParam`](#queryparam)

The path and the query parameters of the request target, with percent
escapes decoded.

Parameters keep their order and duplicates, and a parameter without `=`
has the value `""`. A `+` stays a literal `+`. `Err` on a malformed
percent escape, an empty parameter name, or a component that is not
UTF-8 text.

```medaka
> map
>     (mapSecond (map ((QueryParam name value) => (name, value))))
>     (do
>       request <- parseRequest
>         (encodeUtf8 "GET /find?q=red%20fox&all HTTP/1.1\r\nHost: a\r\n\r\n")
>       parseTargetQuery request)
Ok ("/find", [("q", "red fox"), ("all", "")])
```

[Source of `parseTargetQuery`](../../stdlib/http.mdk#L2453)

### `mediaTypeType`

```
mediaTypeType : MediaType -> String
```

Types: [`MediaType`](#mediatype)

The lowercased type, such as `"text"` for `text/plain`.

[Source of `mediaTypeType`](../../stdlib/http.mdk#L2470)

### `mediaTypeSubtype`

```
mediaTypeSubtype : MediaType -> String
```

Types: [`MediaType`](#mediatype)

The lowercased subtype, such as `"plain"` for `text/plain`.

[Source of `mediaTypeSubtype`](../../stdlib/http.mdk#L2475)

### `parseMediaType`

```
parseMediaType : Bytes -> Result String MediaType
parseMediaType value
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`MediaType`](#mediatype)

The media type in `value`, with type and subtype lowercased, or `Err`
when it is not one. Parameters are checked for form and then dropped.
`value` must be ASCII and at most 4096 bytes.

```medaka
> map (m => (mediaTypeType m, mediaTypeSubtype m))
>     (parseMediaType (encodeUtf8 "Text/HTML; charset=utf-8"))
Ok ("text", "html")
```

[Source of `parseMediaType`](../../stdlib/http.mdk#L2549)

### `decodeRequestBody`

```
decodeRequestBody : Request -> Result String DecodedBody
```

Types: [`Request`](#request), [`Result`](core.md#result), [`DecodedBody`](#decodedbody)

The request body decoded by its `Content-Type`.

`Err` when the field is missing or repeated, when the media type is
invalid, when the body exceeds the ceiling for its kind
(`maxJsonBodyBytes`, `maxTextBodyBytes`, or `maxRawBodyBytes`), or when a
JSON or text body is not valid UTF-8.

```medaka
import http.{DecodedBody(..), Request, decodeRequestBody}
import json.{asString, get}

-- The title in a request that has to carry a JSON object.
titleOf : Request -> Result String String
titleOf request = match decodeRequestBody request
  Ok (JsonBody _ value) =>
    okOr "no title" (andThen (get "title" value) asString)
  Ok _ => Err "expected application/json"
  Err e => Err e
```

[Source of `decodeRequestBody`](../../stdlib/http.mdk#L2603)

