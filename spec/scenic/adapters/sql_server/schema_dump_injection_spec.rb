require "stringio"
require "tmpdir"
require "fileutils"
require "active_support/core_ext/string/indent"

# Schema dumps go through Scenic.load (the Railtie hook) and
# ActiveRecord::SchemaDumper.dump, then schema load evaluates the file.
RSpec.describe "SQL Server view schema dump" do
  # A connection that returns catalog rows from exec_query and implements the
  # schema-dumper hooks ActiveRecord::SchemaDumper.dump calls. View text is
  # listed by the real SQL Server adapter, not by this object.
  class CatalogConnection
    attr_accessor :rows

    def exec_query(*)
      rows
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

    def migration_context
      raise "no migrations"
    end

    def create_schema_dumper(options)
      ActiveRecord::ConnectionAdapters::SchemaDumper.create(self, options)
    end
  end

  before(:all) do
    Scenic.load unless ActiveRecord::SchemaDumper.ancestors.include?(Scenic::SchemaDumper)
  end

  around do |example|
    previous = Scenic.configuration
    previous_verbose = ActiveRecord::Migration.verbose
    Scenic.configuration = Scenic::Configuration.new
    ActiveRecord::Migration.verbose = false
    example.run
  ensure
    Scenic.configuration = previous
    ActiveRecord::Migration.verbose = previous_verbose
  end

  def ruby_interpolation(expression)
    '#{' + expression + '}'
  end

  def stored_view(name, select_list)
    "CREATE VIEW [dbo].[#{name}] AS SELECT #{select_list}"
  end

  def dump_schema(rows)
    connection = CatalogConnection.new
    connection.rows = rows
    connectable = Object.new
    connectable.define_singleton_method(:connection) { connection }
    Scenic.configure do |config|
      config.database = Scenic::Adapters::SqlServer.new(connectable)
    end

    stream = StringIO.new
    ActiveRecord::SchemaDumper.dump(connection, stream)
    stream.string
  end

  def load_dumped_schema(source)
    Dir.mktmpdir("schema-load") do |dir|
      path = File.join(dir, "schema.rb")
      File.write(path, source)
      begin
        Kernel.load(path)
      rescue StandardError
        # View creation has no database in this example. Code embedded in the
        # dumped definition runs while the file is evaluated, before that failure.
      end
    end
  end

  it "does not run Ruby from a view definition when the dumped schema is loaded" do
    Dir.mktmpdir("schema-marker") do |dir|
      marker = File.join(dir, "ruby-marker")
      payload = ruby_interpolation('File.write(' + marker.inspect + ', "executed")')
      schema = dump_schema([
        {
          "name" => "injected_view",
          "definition" => stored_view("injected_view", "'" + payload + "' AS payload"),
        },
      ])

      expect(File.exist?(marker)).to eq(false)

      load_dumped_schema(schema)

      expect(File.exist?(marker)).to eq(false)
    end
  end

  it "does not run a shell command from a view definition when the dumped schema is loaded" do
    Dir.mktmpdir("schema-marker") do |dir|
      marker = File.join(dir, "shell-marker")
      payload = ruby_interpolation('`touch ' + marker + '`')
      schema = dump_schema([
        {
          "name" => "injected_view",
          "definition" => stored_view("injected_view", "'" + payload + "' AS payload"),
        },
      ])

      expect(File.exist?(marker)).to eq(false)

      load_dumped_schema(schema)

      expect(File.exist?(marker)).to eq(false)
    end
  end
end
