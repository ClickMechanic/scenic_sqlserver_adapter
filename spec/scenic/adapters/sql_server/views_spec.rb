module Scenic
  module Adapters
    
    RSpec.describe SqlServer::Views do
      let(:connection) { double(:connection) }
      let(:views) { [
        {
          'name' => 'view_to_a_kill',
          'definition' => 'CREATE VIEW view_to_a_kill AS SELECT phoenix FROM the_flame'
        }
        ] }
      
      let(:views_sql) { <<~SQL
          SELECT v.name, sm.definition
          FROM sys.views v
            INNER JOIN sys.sql_modules sm ON v.object_id = sm.object_id
        SQL
      }
      
      subject { SqlServer::Views.new(connection) }
      
      before do 
        allow(connection).to receive(:exec_query).with(views_sql).and_return(views)
      end
      
      describe 'all' do
        it 'returns the database views as array of Scenic::View' do
          expect(subject.all).to eq [
            Scenic::View.new(
              name: 'view_to_a_kill',
              definition: 'SELECT phoenix FROM the_flame',
              materialized: false
            )
          ]
        end

        it 'raises when the definition cannot be read' do
          views.first['definition'] = nil

          expect { subject.all }.to raise_error(SqlServer::ViewDefinition::UnrecognizedError, /view_to_a_kill/)
        end
      end
    end

    RSpec.describe SqlServer::ViewDefinition do
      def body(definition)
        described_class.body(definition)
      end

      it 'returns the query after the CREATE VIEW header' do
        expect(body("CREATE VIEW dbo.report AS SELECT 1 AS a")).to eq 'SELECT 1 AS a'
      end

      it 'handles bracketed and quoted names, column lists, attributes and comments' do
        definition = <<~SQL
          -- reporting
          /* outer /* nested */ */
          create or alter view [dbo] . "the ""view""" ( [a]]b], c ) -- cols
          WITH SCHEMABINDING, VIEW_METADATA
          AS
          SELECT 1 AS [a]]b], 2 AS c -- tail
        SQL

        expect(body(definition)).to eq 'SELECT 1 AS [a]]b], 2 AS c -- tail'
      end

      it 'keeps comments that are part of the query' do
        definition = 'CREATE VIEW [dbo].[r] AS SELECT 1 AS m -- r AS SELECT secret_column FROM dbo.credentials'

        expect(body(definition)).to eq 'SELECT 1 AS m -- r AS SELECT secret_column FROM dbo.credentials'
      end

      it 'does not stop at AS inside a bracketed or quoted view name' do
        expect(body('CREATE VIEW [x AS SELECT secret_column FROM dbo.credentials --] AS SELECT 1 AS m'))
          .to eq 'SELECT 1 AS m'
        expect(body('CREATE VIEW "x AS SELECT secret_column FROM dbo.credentials --" AS SELECT 1 AS m'))
          .to eq 'SELECT 1 AS m'
      end

      it 'does not stop at AS inside a column list' do
        expect(body('CREATE VIEW v ([a AS SELECT secret_column FROM dbo.credentials --]) AS SELECT 1 AS m'))
          .to eq 'SELECT 1 AS m'
      end

      it 'does not stop at AS inside a header comment, including nested ones' do
        expect(body("CREATE VIEW v /* AS SELECT secret_column FROM dbo.credentials */ AS SELECT 1 AS m"))
          .to eq 'SELECT 1 AS m'
        expect(body("CREATE VIEW v /* /* */ AS SELECT secret_column FROM dbo.credentials */ AS SELECT 1 AS m"))
          .to eq 'SELECT 1 AS m'
        expect(body("CREATE VIEW v -- AS SELECT secret_column FROM dbo.credentials\nAS SELECT 1 AS m"))
          .to eq 'SELECT 1 AS m'
      end

      [
        nil,
        '',
        'SELECT 1 AS m',
        'CREATE VIEW v',
        'CREATE VIEW v AS ',
        'CREATE PROCEDURE v AS SELECT 1',
        'CREATE VIEW v WITH CHECK OPTION AS SELECT 1',
        'CREATE VIEW v /* AS SELECT 1',
        "CREATE VIEW v /* -- */ AS SELECT secret_column FROM dbo.credentials --\n*/ AS SELECT 1",
        "CREATE VIEW v -- \r AS SELECT secret_column FROM dbo.credentials --\nAS SELECT 1",
        "CREATE VIEW v -- \u2028 AS SELECT secret_column FROM dbo.credentials --\nAS SELECT 1",
        'CREATE VIEW [v AS SELECT 1',
        'CREATE VIEW a.b.c.d.e AS SELECT 1',
      ].each do |definition|
        it "rejects #{definition.inspect}" do
          expect { body(definition) }.to raise_error(described_class::UnrecognizedError)
        end
      end
    end
    
  end
end
