# Changelog

This file documents the revision history for BeerFestDB and associated tools.

## [1.3] - 2026-12-12
- Data model and configuration improvements:
  - Moved user-controlled settings from config YAML into the database
  - Added **database-backed system defaults** for currency, sale volume,
      default product category, container size, and public festival/status fields
  - Added **database-backed protection settings** for controlled-vocabulary and
      loader-managed classes, with admin web UI controls and auto-reset
      of protections upon successful data load
  - Updated the entity-relationship diagram
- Stillage planning improvements:
  - Added a new automated **stillage planner** with a web planning view,
      product/category and dispense filters, bay-position validation, and database
      support for writing plans back to cask management records
  - Added configurable bay layout and cask placement options, including
      level-based initialisation and deck capacity handling
  - Added YAML import/export support and example stillage-plan files
  - Added LaTeX stillage-plan report output and command-line usage documentation
  - Added extensive stillage planner tests
- Reporting improvements:
  - Substantially rewrote the R analysis and plotting code around a new
      `Festival` object
  - Added per-day sales, grouped dip, sales heatmap, order-adjustment, and
      proposed-order analysis
  - Replaced and **modernised the dip report** as a parameterised Quarto document
  - Added Docker support for generating Quarto reports
  - Added comprehensive UTF-8 and Latin-1 to LaTeX character mapping
- Web interface and API improvements:
  - Added admin views for SystemDefaults and Protected classes
  - Moved `All Casks Received` tab to new `Stillage Planning` tab handling
      pre-arrival annotation of CaskManagement entries.
  - Improved grid checkbox alignment and landing-page layout
  - Moved current-festival lookup to the database and JSON API
  - Improved Unicode handling for database-derived fields
  - Reworked the dashboard OIDC authentication flow and added
      **access-token support for OIDC-linked client applications**
- Deployment and testing improvements:
  - Added a **smoke-test pipeline** covering database setup, the web application,
      and reporting
  - Added smoke-test and RStudio container image github workflows
  - Added R package testing and build steps to CI
- Bugfixes:
  - Fixed R reporting Unicode errors
  - Fixed CSV and database text encoding issues

## [1.2] - 2026-07-16
- Data model improvements:
  - Added support for **ProductCharacteristic** (e.g. colour, clarity) with full
      CRUD UI, loader support, and cask-end template integration
  - **Password reset system** with email-based workflow
  - Basic user account date tracking (created/accessed/modified/password changed)
  - User email now `NOT NULL`
- Web interface improvements:
  - Added **Country, Currency, ContainerMeasure, BayPosition** admin controlled vocabulary pages
  - Added **CategoryAuth** admin views for role-based access control
  - Add CSRF and current\_festival features supporting the mobile app integration
  - **Confine update/delete/insert operations via webUI/API to the current festival**
  - Updated JS validation of email addresses
  - **Grid navigation and performance improvements**
    - Fixed grid navigation using tab key
    - Highlight empty required fields
    - Improved performance of cascading combobox fields (company->product)
  - Reinstated allergen "Does Not Contain" listing
  - Re-styled main landing page and improved layout
  - Add configurable link to external AWRS website
  - **Full JSON API documentation**
- Reporting / tool dashboard improvements:
  - Advanced dump-to-template **include filters** with test coverage (#31)
  - Added **brewery- and beer-finding page** to the tool dashboard
  - Improved landing page layout; modularised festival selection (#104)
  - Streamlit script wrapped with restart-on-healthcheck-fail
- Deployment improvements:
  - Added Kubernetes deployment instructions
  - Extended Docker Compose example with dashboard included
  - Docker tests now run for PRs to feature branches
- Security improvements:
  - **CSRF protection** across the application
  - Improved HTTP security headers including Content Security Policy
  - Requiring HTTPS in production; additional security headers
  - Role-based restriction on data upload to external public website
- Testing improvements:
  - **Test suite for controller submit/delete actions**
  - Tests that all scripts (`*.pl`) compile without error
  - Tests for `ProductCharacteristicType` controller
  - Improved R package test coverage and doc coverage using roxygen2
  - Tests for comment/missing-data skipping in CsvParser

## [1.1] - 2026-05-25
- Data model improvements:
  - Added support for **cask graveyard information**
  - Added support for **product is_vegan flag**
  - Cask label template updated with graveyard information
- Web interface improvements:
  - **Currency-aware price handling** with reworked PriceMunger/PriceController
  - Admin edit views added for: CompanyRegion, DispenseMethod,
      ProductAllergenType, ContainerSize, SaleVolume, ProductStyle
  - Added gyle and telephone view forms and handler code
- Reporting improvements:
  - **Streamlit-based tool dashboard with OIDC authentication support**
  - Tool dashboard: fetch programme notes view, stock management tools
  - Docker image for the tool dashboard with startup script, favicon, and
      support for changing the listening port
  - Draft example **long bar menu template** added
  - **Arbitrary small label printer** script
  - New Quarto report code and supporting R functions
  - Dump cask and sale price info in getFestivalData R function
- Deployment improvements:
  - **OpenIDConnect provider function** hooked into the webapp via plugin
  - OIDC key generation script added to repository
  - OIDC session storage can use Redis for multi-process deployments
  - Allow app to start up gracefully in the absence of the OpenIDConnect plugin
  - Switched Docker image base to MariaDB
  - **Docker CI workflow with Buildx, QEMU, and push to Docker Hub**
  - Updated README and added Kubernetes deployment example
  - Improved test coverage including OpenIDConnect controller tests
  - Added Docker image test build CI workflow
  - Kubernetes tweaks including cert-manager notes
- Bugfixes:
  - Bug fix for user/role UI support
  - Alter cask_price load to disambiguate order_price handling
  - Add low-no alcohol category to cask end template
  - **Critical security bugfixes (April 2026) (LLM-driven security audit)**
  - Migrate fully away from JSON::DWIW to JSON::MaybeXS
  - Fix for #146: save cask details in absence of dip data
  - Skip fields with NA, NULL and similar missing-data strings (#101)
  - Fix dump where gyle has no casks
  - Fix UTF-8 encoding for `upload_beerlist.pl`
- Other:
  - New Mermaid-format entity-relationship diagram replacing old version
  - Refactored CSV file value parsing into a common Role mixin

## [1.0] - 2020-05-25
- Deployment improvements:
  - **First working Dockerised deployment**
  - Docker Compose configuration for containerised operation
  - Default deployment uses source tree mounted in container

## [0.01] - 2009-01-25 to 2020-05-24
- Prerelease work:
  - **Initial revision, generated by Catalyst (2009-01-25)**
  - Initial DB schema, autogenerated DBIx::Class ORM, prototype data loader, cask-end sign LeTeX generating script
  - ExtJS-based grid editing system for database objects (products and casks, (2009-10))
  - New database schema (September 2009)
  - ODT format export support
  - Festival metadata management in the web UI (2009-11)
  - Ability to switch beers between breweries in the product grid
  - Dip sheet templates and basic dip measurement support (2010-01)
  - Cask end sign template for cider; OODoc output with style templates
  - Tracking fields: vented, tapped, ready to serve (boolean only at present)
  - Stillage and bar location support in DB and UI (2010-05)
  - Nominal ABV on Product for pre-receipt planning
  - Support for perry, apple juice, and foreign beer
  - Added company_region table; Stillaged date column (2010-06)
  - Added ProductOrder table and order batch tracking (2010-12)
  - is_received flag on product_order; auto-population of FestivalProduct
  - Bar price list printing support (2011-01)
  - Default currency and sale volume passed to ExtJS grid editors (#12)
  - Full control over ComboBox stores; ComboBox refresh fixes (#13)
  - Improved look and feel of main page (#9)
  - Company contacts and telephone numbers management (2011-03)
  - Better UTF-8 support in the JSON API
  - Transaction-based loader; telephone type support
  - OrderForm and envelope TT2 templates (2011-04)
  - Additions to template dumper for order form generation
  - Protected database table support in loader
  - Added satnav coordinates to company; sender address in templates
  - PHP callback support for external public web site status lists
  - Adding default product category (2013-01)
  - FastCGI/Apache process-specific session_data files (2013-05)
  - Fixed Root auto method for use without a reverse proxy
  - Admin-level controlled vocab web pages (2017-04)
  - Fixes for product style filtering by category (#22, #24)
  - Remove heavy per-cask status queries for non-stock-control departments
