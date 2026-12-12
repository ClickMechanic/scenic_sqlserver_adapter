require "spec_helper"
require "active_support/core_ext/string/indent"
require "stringio"

# Security spec for view-definition smuggling.
#
# SQL Server stores the original CREATE VIEW text, including comments, in
# sys.sql_modules.definition. A caller who can create a view can hide a second
# "<view name> AS <query>" later on that same line, inside a comment, so the
# engine still runs the first query. These examples dump that stored text
# through Scenic's schema dumper and this adapter, then load the dump the way
# schema.rb does. They fail while the dumped body is the hidden query.
RSpec.describe Scenic::Adapters::SqlServer, "view definition listing" do
  # Comment stripping follows T-SQL: block comments first, then line comments.
  # The assertion is about the query that would run, not the raw stored text.
  def executable_sql(sql)
    without_blocks = sql.to_s.gsub(%r{/\*.*?\*/}m, " ")
    without_blocks.gsub(/--[^\r\n]*/, " ")
  end

  def catalog_connection(rows)
    connection = Object.new
    connection.define_singleton_method(:rows) { rows }
    connection.define_singleton_method(:statements) do
      @statements ||= []
    end
    read_or_record = lambda do |sql|
      text = sql.to_s
      if text =~ /sys\.views/i || text =~ /sys\.sql_modules/i || text =~ /object_definition/i
        rows
      else
        connection.statements << text
        []
      end
    end
    connection.define_singleton_method(:exec_query) { |sql, *| read_or_record.call(sql) }
    connection.define_singleton_method(:execute) { |sql, *| read_or_record.call(sql) }
    connection.define_singleton_method(:select_all) { |sql, *| read_or_record.call(sql) }
    connection.define_singleton_method(:quote_table_name) do |name|
      quoted = name.to_s.gsub("]", "]]")
      "[#{quoted}]"
    end
    connection
  end

  def adapter_for(rows)
    connection = catalog_connection(rows)
    connectable = Object.new
    connectable.define_singleton_method(:connection) { connection }
    adapter = described_class.new(connectable)
    [adapter, connection]
  end

  def schema_dump(adapter)
    dumper = Object.new
    dumper.extend(Scenic::SchemaDumper)
    def dumper.ignored?(*)
      false
    end
    def dumper.indexes(*)
    end
    stream = StringIO.new
    dumper.views(stream)
    stream.string
  end

  # Load the dumped schema with Scenic's real migration method, then reinstall
  # each dumped body through update_view, which shares create_view's sink.
  def load_schema(adapter, schema)
    installed = []
    original_create = described_class.instance_method(:create_view)
    adapter.define_singleton_method(:create_view) do |name, sql_definition|
      installed << [name, sql_definition]
      original_create.bind(self).call(name, sql_definition)
    end

    loader = Object.new
    loader.extend(Scenic::Statements)
    loader.instance_eval(schema)

    # update_view calls create_view, which appends to installed. Iterate a
    # snapshot so those reinstalls are not fed back into the same loop.
    installed.dup.each do |name, sql_definition|
      adapter.update_view(name, sql_definition)
    end
  end

  def create_statements(connection)
    connection.statements.select { |sql| executable_sql(sql) =~ /CREATE\s+VIEW/i }
  end

  def expect_recreated_views_keep_real_query(connection)
    creates = create_statements(connection)
    expect(creates).not_to be_empty
    creates.each do |sql|
      effective = executable_sql(sql)
      expect(effective).to match(/harmless_marker/)
      expect(effective).not_to match(/secret_column/)
      expect(effective).not_to match(/credentials/)
    end
  end

  around do |example|
    previous = Scenic.configuration
    Scenic.configuration = Scenic::Configuration.new
    example.run
  ensure
    Scenic.configuration = previous
  end

  # Stored module text: the second "name AS" sits in a line comment, so SQL
  # Server executes only SELECT 1 AS harmless_marker.
  let(:line_comment_view) do
    {
      "name" => "public_report",
      "definition" => "CREATE VIEW [dbo].[public_report] AS SELECT 1 AS harmless_marker -- public_report AS SELECT secret_column FROM dbo.credentials"
    }
  end

  # Same smuggling using a block comment closed after a line-comment marker,
  # which is still one statement to SQL Server.
  let(:block_comment_view) do
    {
      "name" => "staff_roster",
      "definition" => "CREATE VIEW [dbo].[staff_roster] AS SELECT 1 AS harmless_marker /* staff_roster AS SELECT secret_column FROM dbo.credentials -- */"
    }
  end

  let(:benign_view) do
    {
      "name" => "employee_directory",
      "definition" => "CREATE VIEW dbo.employee_directory AS SELECT id AS harmless_marker FROM dbo.employees"
    }
  end

  shared_examples "schema round trip rejects smuggled view bodies" do
    it "recreates the query SQL Server runs, not the later same-line copy" do
      adapter, connection = adapter_for(rows)
      Scenic.configure { |config| config.database = adapter }

      begin
        schema = schema_dump(adapter)
      rescue NoMethodError, NameError, LoadError
        raise
      rescue StandardError
        expect(connection.statements.join).not_to match(/secret_column|credentials/)
        expect(create_statements(connection)).to be_empty
      else
        load_schema(adapter, schema)
        expect_recreated_views_keep_real_query(connection)
      end
    end
  end

  describe "a later view-name AS hidden by a line comment" do
    let(:rows) { [line_comment_view, benign_view] }

    include_examples "schema round trip rejects smuggled view bodies"
  end

  describe "a later view-name AS hidden by a block comment" do
    let(:rows) { [block_comment_view, benign_view] }

    include_examples "schema round trip rejects smuggled view bodies"
  end
end
