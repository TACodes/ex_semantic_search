# Test document sources and licenses

These third-party documents are used by the test suite and by
`mix search.eval` (search quality evaluation). They are **not included in the
repository**: download each one from its source and save it under the path in
the first column (relative to `test/data/`). Tests tagged `:test_documents`
run only when all of them are present; `mix search.eval` uses the ones it
finds. They remain under their own licenses, not this project's MIT license.

Three files are conversions, made once with LibreOffice (`soffice --headless
--convert-to pdf|docx FILE`) and poppler: the CUAD contract (plain text to
PDF), RFC 9700 (HTML to DOCX), and the scanned page (page 1 of the contract
PDF rendered to a 150 dpi image with `pdftoppm` and wrapped in a PDF with no
text layer). The 10-K Markdown files are text conversions of the same
filings; the eval and tests use the PDFs except where noted in the test.

| File | Type | Source | License / status |
|---|---|---|---|
| `meta-10-k.pdf`, `meta-10-k.md` | Report | Meta Platforms, Inc. Form 10-K for fiscal 2022, SEC EDGAR | Public SEC filing |
| `goog-10-k.pdf`, `goog-10-k.md` | Report | Alphabet Inc. Form 10-K for fiscal 2024, SEC EDGAR | Public SEC filing |
| `eval/fed-fsr-2024-04.pdf` | Report | Board of Governors of the Federal Reserve System, *Financial Stability Report*, April 2024 — https://www.federalreserve.gov/publications/files/financial-stability-report-20240419.pdf | Public domain; source: Board of Governors of the Federal Reserve System |
| `eval/gdpr-uk.html` | Legal | Regulation (EU) 2016/679 (United Kingdom General Data Protection Regulation), revised version from legislation.gov.uk — https://www.legislation.gov.uk/eur/2016/679/data.html | Contains public sector information licensed under the [Open Government Licence v3.0](https://www.nationalarchives.gov.uk/doc/open-government-licence/version/3/) |
| `eval/cuad-master-supply-agreement.pdf` | Legal | "Master Supply Agreement" (Premier Nutrition Company / Fonterra (USA)), from the Contract Understanding Atticus Dataset (CUAD v1), The Atticus Project — https://github.com/TheAtticusProject/cuad. Converted from the dataset's plain text to PDF with LibreOffice. | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) |
| `eval/nist-sp-800-63b.pdf` | Technical | NIST Special Publication 800-63B, *Digital Identity Guidelines: Authentication and Lifecycle Management* — https://nvlpubs.nist.gov/nistpubs/SpecialPublications/NIST.SP.800-63b.pdf | U.S. Government work, not subject to copyright in the United States |
| `eval/rfc9700.docx` | Technical | RFC 9700, *Best Current Practice for OAuth 2.0 Security*, IETF — https://www.rfc-editor.org/rfc/rfc9700.html. Converted from HTML to DOCX with LibreOffice; text unmodified. | Copyright IETF Trust and the document authors; reproduced under BCP 78 and the [IETF Trust Legal Provisions](https://trustee.ietf.org/license-info) |
| `eval/sbert-d19-1410.pdf` | Research | Reimers & Gurevych, *Sentence-BERT: Sentence Embeddings using Siamese BERT-Networks*, EMNLP-IJCNLP 2019 — https://aclanthology.org/D19-1410/ | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) (ACL Anthology) |
| `eval/dpr-2020-emnlp-main-550.pdf` | Research | Karpukhin et al., *Dense Passage Retrieval for Open-Domain Question Answering*, EMNLP 2020 — https://aclanthology.org/2020.emnlp-main.550/ | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) (ACL Anthology) |
| `eval/scanned-contract-page.pdf` | OCR test | Page 1 of `eval/cuad-master-supply-agreement.pdf`, rendered to a 150 dpi image and wrapped in a PDF with no text layer, like a scanner produces | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) (as its source) |
