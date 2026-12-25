Thanks for the clear report and the reproduction. You're right: `parseBody()` only looked for a `filename` and never checked the disposition type.

This is fixed in `angel3_framework` 10.6.0. If any part of a `multipart/form-data` body has a disposition other than `form-data`, `parseBody()` now throws a 400, like for other malformed multipart input:

> Invalid multipart body: the Content-Disposition of a part is not form-data.

With your sample, the `form-data` request still reports one file, and the `attachment` one gets the 400.

- The check also covers parts without a `filename`. An `attachment` or `inline` part of that kind used to be accepted as a text field.
- The comparison ignores case, so `FORM-DATA` is still accepted.

10.6.0 also enforces the other rule you quote: a part without a `name` is a 400. Before, a file without one was added to `req.uploadedFiles` with a `null` name, and a text part was ignored. This is listed as a breaking change, since a client that leaves out the name worked until now. An empty name (`name=""`) is still accepted.

If you can't upgrade yet, the check on `file.formData.contentDisposition.value` that you mention works for file parts on 10.5.0, but not for text fields.
