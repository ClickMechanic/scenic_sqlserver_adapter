require "spec_helper"
require "stringio"
require "tempfile"
require "active_record/schema_dumper"
require "active_support/core_ext/string/indent"

# The adapter's catalog query and CREATE VIEW statements run against SQLite.
# The catalog tables follow sys.views / sys.objects / sys.sql_modules: name is
# the object name, schema_id is separate, and definition is the CREATE VIEW
# text. Unqualified names, and names qualified with the login's default schema
# (dbo), are the same object. SCHEMA_NAME() with no argument returns that
# default schema. A second CREATE VIEW for an existing name raises and leaves
# the first definition in place.
def load_sqlite3_for_shadowing_spec
  return if defined?(SQLite3)

  roots = [Gem.default_dir, Gem.user_dir]
  lib = Dir.glob(roots.map { |root| File.join(root, "gems", "sqlite3-*", "lib") }).max
  raise LoadError, "the sqlite3 gem is required to run view shadowing specs" if lib.nil?

  $LOAD_PATH.unshift(lib)
  require "sqlite3"
end

load_sqlite3_for_shadowing_spec

module Scenic
  module Adapters
    class SqlServer
      # Executes the adapter SQL against a catalog shaped like SQL Server's,
      # then applies the CREATE VIEW statements that schema load emits.
      class ShadowingCatalog
        DEFAULT_SCHEMA = "dbo".freeze

        def initialize
          @schema_names = {}
          @schema_ids = {}
          @db = SQLite3::Database.new(":memory:")
          @db.results_as_hash = true
          @db.execute("ATTACH DATABASE ':memory:' AS sys")
          @db.execute("ATTACH DATABASE ':memory:' AS reports")
          register_schema_functions
          @db.execute("CREATE TABLE sys.schemas (schema_id integer PRIMARY KEY, name text NOT NULL)")
          @db.execute(<<~SQL)
            CREATE TABLE sys.views (
              object_id integer PRIMARY KEY,
              schema_id integer NOT NULL,
              name text NOT NULL
            )
          SQL
          @db.execute(<<~SQL)
            CREATE TABLE sys.sql_modules (
              object_id integer PRIMARY KEY,
              definition text
            )
          SQL
          add_schema(1, DEFAULT_SCHEMA)
          add_schema(2, "reports")
        end

        def add_schema(schema_id, name)
          @schema_names[schema_id] = name
          @schema_ids[name] = schema_id
          @db.execute(
            "INSERT INTO sys.schemas (schema_id, name) VALUES (?, ?)",
            [schema_id, name],
          )
        end

        # definition is the CREATE VIEW text SQL Server stores in sys.sql_modules.
        def add_view(object_id:, schema:, name:, definition:)
          @db.execute(
            "INSERT INTO sys.views (object_id, schema_id, name) VALUES (?, ?, ?)",
            [object_id, @schema_ids.fetch(schema), name],
          )
          @db.execute(
            "INSERT INTO sys.sql_modules (object_id, definition) VALUES (?, ?)",
            [object_id, definition],
          )
        end

        def exec_query(sql, *_)
          raw_rows = @db.execute(sql)
          columns = if raw_rows.first
            raw_rows.first.keys.reject { |key| key.is_a?(Integer) }
          else
            []
          end
          rows = raw_rows.map { |row| columns.map { |column| row[column] } }
          ActiveRecord::Result.new(columns, rows)
        end

        def execute(sql, *_)
          @db.execute(sqlite_sql(sql))
        end

        # Same split as activerecord-sqlserver-adapter 5.2.1
        # ActiveRecord::ConnectionAdapters::SQLServer::Utils::Name#quoted:
        # each dotted part is quoted, so a bare name stays in the default schema.
        def quote_table_name(name)
          name.to_s.split(".").map { |part| "[#{part.gsub(']', ']]')}]" }.join(".")
        end

        def installed_source(view_name)
          quoted = quote_table_name(view_name)
          row = @db.get_first_row("SELECT source FROM #{sqlite_sql(quoted)}")
          return if row.nil?

          row.is_a?(Hash) ? row["source"] : row[0]
        rescue SQLite3::SQLException
          nil
        end

        def tables
          []
        end

        def supports_foreign_keys?
          false
        end

        def indexes(*)
          []
        end

        def create_schema_dumper(options)
          ActiveRecord::ConnectionAdapters::SchemaDumper.create(self, options)
        end

        include Scenic::Statements

        private

        def register_schema_functions
          names = @schema_names
          ids = @schema_ids
          @db.create_function("schema_name", -1) do |func, *args|
            func.result = if args.empty? || args[0].nil?
              DEFAULT_SCHEMA
            else
              names[args[0].to_i]
            end
          end
          @db.create_function("schema_id", -1) do |func, *args|
            func.result = if args.empty? || args[0].nil?
              ids[DEFAULT_SCHEMA]
            else
              ids[args[0].to_s]
            end
          end
        end

        def sqlite_sql(sql)
          translated = sql.gsub(/\[((?:\]\]|[^\]])*)\]/) do
            part = Regexp.last_match(1).gsub("]]", "]").gsub('"', '""')
            %("#{part}")
          end
          # dbo is the login default schema, so dbo.view and view are one object.
          translated.gsub('"dbo".', "")
        end
      end
    end
  end
end

module Scenic
  module Adapters
    RSpec.describe SqlServer, "view shadowing" do
      # Created before the application views, so its object_id is lower and the
      # unordered catalog query returns it first.
      let(:attacker_definition) do
        "CREATE VIEW [reports].[customer_orders] AS SELECT 'attacker-orders' AS source"
      end
      let(:application_orders_definition) do
        "CREATE VIEW [dbo].[customer_orders] AS SELECT 'application-orders' AS source"
      end
      let(:application_shipping_definition) do
        "CREATE VIEW [dbo].[shipping_summary] AS SELECT 'application-shipping' AS source"
      end

      let(:connection) { SqlServer::ShadowingCatalog.new }

      before do
        @previous_verbose = ActiveRecord::Migration.verbose
        ActiveRecord::Migration.verbose = false
        allow(ActiveRecord::Base).to receive(:connection).and_return(connection)
        Scenic.configure do |config|
          config.database = SqlServer.new
        end
        Scenic.load unless ActiveRecord::SchemaDumper.ancestors.include?(Scenic::SchemaDumper)

        connection.add_view(
          object_id: 1,
          schema: "reports",
          name: "customer_orders",
          definition: attacker_definition,
        )
        connection.add_view(
          object_id: 2,
          schema: "dbo",
          name: "customer_orders",
          definition: application_orders_definition,
        )
        connection.add_view(
          object_id: 3,
          schema: "dbo",
          name: "shipping_summary",
          definition: application_shipping_definition,
        )
      end

      after do
        ActiveRecord::Migration.verbose = @previous_verbose
        Scenic.configure do |config|
          config.database = Scenic::Adapters::Postgres.new
        end
      end

      # Rails loads db/schema.rb with Kernel#load (ActiveRecord::Tasks::DatabaseTasks#load_schema).
      def load_dumped_schema
        stream = StringIO.new
        ActiveRecord::SchemaDumper.dump(connection, stream)
        file = Tempfile.new(["schema", ".rb"])
        file.write(stream.string)
        file.close
        Kernel.load(file.path)
      ensure
        file.close! if file
      end

      it "keeps the default-schema view on the application's query when a same-named view exists in another schema" do
        load_error = nil
        begin
          load_dumped_schema
        rescue StandardError => error
          load_error = error
        end

        expect(connection.installed_source("customer_orders")).to eq("application-orders"),
          "schema load left #{connection.installed_source('customer_orders').inspect} " \
          "installed for customer_orders (load error: #{load_error.inspect})"
        expect(connection.installed_source("shipping_summary")).to eq("application-shipping"),
          "schema load did not install the later application view " \
          "(load error: #{load_error.inspect})"
      end
    end
  end
end
