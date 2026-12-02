require "minitest/autorun"
require "flog"

class Flog
  attr_writer :calls

  class NotRubyParser # TODO: remove once upstreamed
    attr_accessor :scopes

    def initialize scopes:nil
      super()
      self.scopes = [scopes] if scopes
    end

    # overridden from prism to add scopes arg
    def parse(source, filepath = "(string)")
      translate(Prism.parse(source, filepath:, partial_script: true, scopes:), filepath)
    end
  end

end

class FlogTest < Minitest::Test
  def setup_flog
    old_stdin = $stdin
    $stdin = StringIO.new "2 + 3"
    $stdin.rewind

    @flog.flog "-"              # @flog can be Flog or FlogCLI
  ensure
    $stdin = old_stdin
  end
end

class TestFlog < FlogTest
  def setup
    @flog = Flog.new
  end

  def test_add_to_score
    assert_empty @flog.calls
    setup_my_klass

    expected = {"MyKlass::Base#mymethod" => {"blah" => 42.0}}
    assert_equal expected, @flog.calls

    @flog.add_to_score "blah", 2

    expected["MyKlass::Base#mymethod"]["blah"] = 44.0
    assert_equal expected, @flog.calls
  end

  def test_average
    test_process_and

    assert_in_epsilon 1.0, @flog.average
  end

  def test_flog
    setup_flog

    exp = { "main#none" => { :+ => 1.0, :magic_number => 0.6 } }
    assert_equal exp, @flog.calls

    assert_in_epsilon 1.6, @flog.total_score unless @flog.option[:methods]
    assert_equal 3, @flog.mass["-"]
  end

  def test_flog_ruby
    ruby = "2 + 3"
    file = "sample.rb"

    @flog.flog_ruby ruby, file
    @flog.calculate_total_scores

    exp = { "main#none" => { :+ => 1.0, :magic_number => 0.6 } }
    assert_equal exp, @flog.calls

    assert_in_epsilon 1.6, @flog.total_score unless @flog.option[:methods]
    assert_equal 3, @flog.mass[file]
  end

  def test_flog_erb
    old_stdin = $stdin
    $stdin = StringIO.new "2 + <%= blah %>"
    $stdin.rewind

    o, e = capture_io do
      @flog.flog "-"
    end

    assert_equal "", o
    assert_match(/stupid lemmings/, e)
  ensure
    $stdin = old_stdin
  end

  def test_penalize_by
    assert_in_epsilon 1, @flog.multiplier
    @flog.penalize_by 2 do
      assert_in_epsilon 3, @flog.multiplier
    end
    assert_in_epsilon 1, @flog.multiplier
  end

  def test_penalize_by__underflow_does_not_change_score
    assert_equal 1.0, @flog.multiplier # floats=immediates, so equal will work

    n = 1000
    compound_penalty = -> {
      @flog.penalize_by 0.1 do
        n -= 1
        if n.zero? then
          assert_in_epsilon 101, @flog.multiplier
        else
          compound_penalty.call
        end
      end
    }

    compound_penalty.call

    assert_equal 1.0, @flog.multiplier
  end

  def test_process__iter_lasgn
    # x = Hash.new { |h, k| h[k] = 1.0 }
    sexp = s(:lasgn, :x,
             s(:iter, s(:call, s(:const, :Hash), :new), s(:args, :h, :k),
               s(:attrasgn, s(:lvar, :h), :[]=, s(:lvar, :k), s(:lit, 1.0))))

    assert_process(sexp, 2.65,
                   block_call: 1.0, new: 1.0, assignment: 2.1, magic_number: 0.275)
  end

  def test_process__iter_cdecl
    # X = Hash.new { |h, k| h[k] = 1.0 }
    sexp = s(:cdecl, :X,
             s(:iter, s(:call, s(:const, :Hash), :new), s(:args, :h, :k),
               s(:attrasgn, s(:lvar, :h), :[]=, s(:lvar, :k), s(:lit, 1.0))))

    @klass = "X"
    assert_process(sexp, 2.65,
                   block_call: 1.0, new: 1.0, assignment: 2.1, magic_number: 0.275)
  end

  def test_process__iter_cdecl_methods
    ruby = <<~RUBY
      module A
        B = Data.define(:b) do
          def to_s = ""
        end

        C = Struct.new(:c) do
          def to_s = ""
        end
      end
    RUBY

    sexp = s(:module, :A,
             s(:cdecl, :B,
               s(:iter, s(:call, s(:const, :Data), :define, s(:lit, :b)), 0,
                 s(:defn, :to_s, s(:args), s(:str, "")))),
             s(:cdecl, :C,
               s(:iter, s(:call, s(:const, :Struct), :new, s(:lit, :c)), 0,
                 s(:defn, :to_s, s(:args), s(:str, "")))))

    sexp = assert_parse sexp, ruby # now with line numbers!

    assert_process(sexp, 3.464,
                   "A::B#none" => {assignment: 1.0, block_call: 1.0, define: 1.0},
                   "A::C#none" => {assignment: 1.0, block_call: 1.0, new: 1.0})

    exp = {
      "A::B#to_s" => "file.rb:3-3",
      "A::C#to_s" => "file.rb:7-7",
    }
    assert_equal exp, @flog.method_locations
  end

  def test_process_alias
    sexp = s(:alias, s(:lit, :a), s(:lit, :b))

    assert_process sexp, 2.0, :alias => 2.0
  end

  def test_process_and
    sexp = s(:and, s(:lit, :a), s(:lit, :b))

    assert_process sexp, 1.0, :branch => 1.0
  end

  def test_process_attrasgn
    sexp = s(:attrasgn,
             s(:call, nil, :a),
             :[]=,
             s(:splat,
               s(:call, nil, :b)),
             s(:call, nil, :c))

    assert_process(sexp, 3.162,
                   :c => 1.0, :b => 1.0, :a => 1.0, :assignment => 1.0)
  end

  # def test_process_attrset
  #   sexp = s(:attrset, :@writer)
  #
  #   assert_process(sexp, 3.162,
  #                  :c => 1.0, :b => 1.0, :a => 1.0, :assignment => 1.0)
  #
  #   flunk "Not yet"
  # end

  def test_process_block
    sexp = s(:block, s(:and, s(:lit, :a), s(:lit, :b)))

    assert_process sexp, 1.1, :branch => 1.1 # 10% penalty over process_and
  end

  def test_process_block_pass__call
    sexp = s(:call, nil, :a,
             s(:block_pass,
               s(:call, nil, :b)))

    assert_process(sexp, 3.4,
                   :a              => 1.0,
                   :block_pass     => 1.2,
                   :b              => 1.2)
  end

  def test_process_block_pass__to_proc
    sexp = s(:call, nil, :a,
             s(:block_pass, s(:lit, :to_i)))

    assert_process(sexp, 2.2,
                   :a              => 1.0,
                   :block_pass     => 1.2)
  end

  def test_process_block_pass_colon2
    sexp = s(:call, nil, :a,
             s(:block_pass,
               s(:colon2, s(:const, :A), :B)))

    assert_process(sexp, 2.2,
                   :a              => 1.0,
                   :block_pass     => 1.2)
  end

  def test_process_block_pass__hash_wtf
    sexp = s(:call, nil, :a,
             s(:block_pass,
               s(:hash, s(:lit, :a), s(:lit, :b))))

    assert_process(sexp, 14.2,
                   :a              => 1.0,
                   :block_pass     => 1.2,
                   :to_proc_icky!  => 12.0)
  end

  def test_process_block_pass_iter
    sexp = s(:block_pass,
             s(:iter, s(:call, nil, :lambda), nil, s(:lit, 1)))

    assert_process(sexp, 12.316,
                   :magic_number    =>  0.275,
                   :block_pass    =>  1.0,
                   :lambda        =>  1.0,
                   :block_call    =>  1.0,
                   :to_proc_icky! => 10.0)
  end

  def test_process_block_pass_lasgn
    sexp = s(:block_pass,
             s(:lasgn,
               :b,
               s(:iter, s(:call, nil, :lambda), nil, s(:lit, 1))))

    assert_process(sexp, 17.333,
                   :magic_number    =>  0.275,
                   :block_pass    =>  1.0,
                   :lambda        =>  1.0,
                   :assignment    =>  1.0,
                   :block_call    =>  1.0,
                   :to_proc_lasgn => 15.0)
  end

  def test_process_block_pass__nil
    sexp = s(:block_pass)

    assert_process(sexp, 1.0,
                   :block_pass    =>  1.0)
  end

  def test_process_call
    sexp = s(:call, nil, :a)                                       # a
    assert_process sexp, 1.0, :a => 1.0
  end

  def test_process_call2
    sexp = s(:call, s(:call, nil, :a), :b)                         # a.b
    assert_process sexp, 2.2, :a => 1.2, :b => 1.0
  end

  def test_process_call3
    sexp = s(:call, s(:call, s(:call, nil, :a), :b), :c)           # a.b.c
    assert_process sexp, 3.6, :a => 1.4, :b => 1.2, :c => 1.0
  end

  def test_process_call__block_arg # a(&b)
    ruby = "a(&b)"
    sexp = s(:call, nil, :a, s(:block_pass, s(:lvar, :b)))

    assert_parse sexp, ruby

    assert_process(sexp, 2.2,
                   :a          => 1,
                   :block_pass => 1.2)
  end

  def test_process_call__block_arg_call  # a(&b.c)
    ruby = "a(&b.c)"
    sexp = s(:call, nil, :a, s(:block_pass, s(:call, s(:lvar, :b), :c)))

    assert_parse sexp, ruby

    assert_process(sexp, 3.4,
                   :a          => 1,
                   :c          => 1.2,
                   :block_pass => 1.2)
  end

  def test_process_call__block_arg_safe_call # a(&b&.c)
    ruby = "a(&b&.c)"
    sexp = s(:call, nil, :a, s(:block_pass, s(:safe_call, s(:lvar, :b), :c)))

    assert_parse sexp, ruby

    assert_process(sexp, 15.40,
                   :a             => 1,
                   :block_pass    => 1.2,
                   :c             => 1.2,
                   :to_proc_icky! => 12)
  end

  def test_process_safe_call2
    sexp = s(:safe_call, s(:call, nil, :a), :b)                    # a&.b
    assert_process sexp, 2.3, :a => 1.3, :b => 1.0
  end

  def test_process_safe_call3
    sexp = s(:safe_call, s(:safe_call, s(:call, nil, :a), :b), :c) # a&.b&.c

    assert_process sexp, 3.9, :a => 1.6, :b => 1.3, :c => 1.0
  end

  def test_process_case
    case :a
    when :a
      42
    end


    sexp = s(:case,
             s(:lit, :a),
             s(:when, s(:array, s(:lit, :a)), s(:nil)),
             nil)

    assert_process sexp, 2.1, :branch => 2.1
  end

  def test_process_class
    @klass = "X::Y"

    sexp = s(:class,
             s(:colon2, s(:const, :X), :Y), nil,
             s(:scope, s(:lit, 42)))

    assert_process sexp, 0.25, :magic_number => 0.25
  end

  # TODO:
  # 392:  alias :process_or :process_and
  # 475:  alias :process_iasgn :process_dasgn_curr
  # 476:  alias :process_lasgn :process_dasgn_curr
  # 501:  alias :process_rescue :process_else
  # 502:  alias :process_when   :process_else
  # 597:  alias :process_until :process_while


  # def test_process_dasgn_curr
  #   flunk "Not yet"
  # end

  def test_process_defn
    @meth = "#x"

    sexp = s(:defn, :x,
             s(:args, :y),
             s(:scope,
               s(:block,
                 s(:lit, 42))))

    assert_process sexp, 0.275, :magic_number => 0.275
  end

  def test_process_defn_in_self
    sexp = s(:sclass, s(:self),
             s(:defn, :x,
               s(:args, :y),
                 s(:lit, 42)))

    setup
    @flog.process sexp
    @flog.calculate_total_scores

    exp = {'main::x' => {:magic_number => 0.375}, 'main#none' => {:sclass => 5.0}}
    assert_equal exp, @flog.calls

    assert_in_delta 5.375, @flog.total_score
  end

  def test_process_defn_in_self_after_self
    sexp = s(:sclass, s(:self),
             s(:sclass, s(:self), s(:self)),
             s(:defn, :x,
               s(:args, :y),
                 s(:lit, 42)))

    setup
    @flog.process sexp
    @flog.calculate_total_scores

    exp = {'main::x' => {:magic_number => 0.375}, 'main#none' => {:sclass => 12.5}}
    assert_equal exp, @flog.calls

    assert_in_delta 12.875, @flog.total_score
  end

  def test_process_defs
    @meth = "::x" # HACK, I don't like this

    sexp = s(:defs, s(:self), :x,
             s(:args, :y),
             s(:scope,
               s(:block,
                 s(:lit, 42))))

    assert_process sexp, 0.275, :magic_number => 0.275
  end

  # FIX: huh? over-refactored?
  # def test_process_else
  #   flunk "Not yet"
  # end

  def test_process_if
    sexp = s(:if,
             s(:call, nil, :b), # outside block, not penalized
             s(:call, nil, :a), nil)

    assert_process sexp, 2.326, :branch => 1.0, :b => 1.0, :a => 1.1
  end

  def test_process_iter
    sexp = s(:iter,
             s(:call, nil, :loop), nil,
             s(:if, s(:true), s(:break), nil))

    assert_process sexp, 2.326, :loop => 1.0, :branch => 1.1, :block_call => 1
  end

  def test_process_iter__it
    skip "n/a" if RUBY_VERSION < "3.4"

    ruby = "blah { puts it }"
    sexp = s(:iter,
             s(:call, nil, :blah), 0,
             s(:call, nil, :puts, s(:lvar, :it)))

    assert_parse sexp, ruby

    assert_process sexp, 2.326, blah: 1, block_call: 1, puts: 1.1
  end

  def test_process_iter__lvar__1
    ruby = "blah { puts _1 }"
    sexp = s(:iter,
             s(:call, nil, :blah), 0,
             s(:call, nil, :puts, s(:lvar, :_1)))

    assert_parse sexp, ruby

    assert_process sexp, 2.326, blah: 1, block_call: 1, puts: 1.1
  end

  def test_process_iter_dsl
    # task :blah do
    #   something
    # end

    sexp = s(:iter,
             s(:call, nil, :task, s(:lit, :blah)),
             nil,
             s(:call, nil, :something))

    @klass, @meth = "task", "#blah"

    assert_process sexp, 2.0, :something => 1.0, :task => 1.0
  end

  def test_process_iter_dsl_regexp
    # task /regexp/ do
    #   something
    # end

    sexp = s(:iter,
             s(:call, nil, :task, s(:lit, /regexp/)),
             nil,
             s(:call, nil, :something))

    @klass, @meth = "task", "#/regexp/"

    assert_process sexp, 2.0, :something => 1.0, :task => 1.0
  end

  def test_process_iter_dsl_hash
    # task :woot => 42 do
    #   something
    # end

    sexp = s(:iter,
             s(:call, nil, :task, s(:hash, s(:lit, :woot), s(:lit, 42))),
             nil,
             s(:call, nil, :something))

    @klass, @meth = "task", "#woot"

    assert_process sexp, 2.3, :something => 1.0, :task => 1.0, :magic_number => 0.3
  end

  def test_process_iter_dsl_hash_when_hash_empty
    # task({}) do
    #   something
    # end

    sexp = s(:iter,
             s(:call, nil, :task, s(:hash)),
             nil,
             s(:call, nil, :something))

    assert_process sexp, 2.326, :something => 1.1, :task => 1.0, :block_call => 1
  end

  def test_process_iter_dsl_namespaced
    # namespace :blah do
    #   task :woot => 42 do
    #     something
    #   end
    # end

    sexp = s(:iter,
             s(:call, nil, :namespace, s(:lit, :blah)),
             nil,
             s(:iter,
               s(:call, nil, :task, s(:hash, s(:lit, :woot), s(:lit, 42))),
               nil,
               s(:call, nil, :something)))

    @klass, @meth = "namespace(blah)::task", "woot"

    score = 3.3
    hash  = {
      "namespace(blah)::task#woot" => {
        :something  => 1.0,
        :magic_number => 0.3,
        :task       => 1.0,
      },
      "namespace#blah" => {
        :namespace => 1.0,
      },
    }

    setup
    @flog.process sexp
    @flog.calculate_total_scores

    assert_equal hash, @flog.calls
    assert_in_delta score, @flog.total_score
  end

  def test_process_lit
    sexp = s(:lit, :y)
    assert_process sexp, 0.0
  end

  def test_process_lit_int
    sexp = s(:lit, 42)
    assert_process sexp, 0.25, :magic_number => 0.25
  end

  def test_process_lit_int__const
    sexp = s(:cdecl, :X, s(:lit, 42))
    assert_process sexp, 1.0
  end

  def test_process_lit_float # and other lits
    sexp = s(:lit, 3.1415)
    assert_process sexp, 0.25, :magic_number => 0.25
  end

  def test_process_lit_float__const
    sexp = s(:cdecl, :X, s(:lit, 3.1415))
    assert_process sexp, 1.0
  end

  def test_process_lit_complex
    sexp = eval 's(:lit, 0+1i)' # stupid emacs is borking on the complex
    assert_process sexp, 0.25
  end

  def test_process_lit_bad
    assert_raises RuntimeError do
      @flog.process s(:lit, Object.new)
    end
  end

  def test_process_masgn
    sexp = s(:masgn,
             s(:array, s(:lasgn, :a), s(:lasgn, :b)),
             s(:to_ary, s(:call, nil, :c)))

    assert_process sexp, 3.162, :c => 1.0, :assignment => 3.0
  end

  def test_process_masgn_cdecl
    # A, B = []
    sexp = s(:masgn,
             s(:array, s(:cdecl, :A), s(:cdecl, :B)),
             s(:to_ary, s(:array)))

    assert_process sexp, 3.0, assignment: 3.0
  end

  def test_process_module
    @klass = "X::Y"

    sexp = s(:module,
             s(:colon2, s(:const, :X), :Y),
             s(:scope, s(:lit, 42)))

    assert_process sexp, 0.25, :magic_number => 0.25
  end

  def test_process_sclass
    sexp = s(:sclass, s(:self), s(:scope, s(:lit, 42)))
    assert_process sexp, 5.375, :sclass => 5.0, :magic_number => 0.375
  end

  def test_process_super
    sexp = s(:super)
    assert_process sexp, 1.0, :super => 1.0

    sexp = s(:super, s(:lit, 42))
    assert_process sexp, 1.25, :super => 1.0, :magic_number => 0.25
  end

  def test_process_while
    sexp = s(:while,
             s(:call, nil, :a),
             s(:call, nil, :b),
             true)

    assert_process sexp, 2.417, :branch => 1.0, :a => 1.1, :b => 1.1
  end

  def test_process_yield
    sexp = s(:yield)
    assert_process sexp, 1.00, :yield => 1.0

    sexp = s(:yield, s(:lit, 4))
    assert_process sexp, 1.25, :yield => 1.0, :magic_number => 0.25

    sexp = s(:yield, s(:lit, 42), s(:lit, 24))
    assert_process sexp, 1.50, :yield => 1.0, :magic_number => 0.50
  end

  def test_score_method
    assert_in_epsilon 3.0, @flog.score_method(:blah       => 3.0)
    assert_in_epsilon 4.0, @flog.score_method(:assignment => 4.0)
    assert_in_epsilon 2.0, @flog.score_method(:branch     => 2.0)
    assert_in_epsilon 5.0, @flog.score_method(:blah       => 3.0, # distance formula
                                              :branch     => 4.0)
  end

  def test_total_score
    @flog.add_to_score "blah", 2
    @flog.calculate_total_scores

    assert_in_epsilon 2.0, @flog.total_score
  end

  def test_max_method
    @flog.calls = {
      "main#none" => {"foo" => 2.0, "bar" => 4.0},
      "main#meth_one" => {"foo" => 1.0, "bar" => 1.0},
      "main#meth_two" => {"foo" => 2.0, "bar" => 14.0},
    }

    @flog.calculate_total_scores
    assert_equal ["main#meth_two", 16.0], @flog.max_method
  end

  def test_max_score
    @flog.calls = {
      "main#none"     => {"foo" => 2.0, "bar" => 4.0},
      "main#meth_one" => {"foo" => 1.0, "bar" => 1.0},
      "main#meth_two" => {"foo" => 2.0, "bar" => 14.0},
    }
    @flog.calculate_total_scores

    assert_in_epsilon 16.0, @flog.max_score
  end

  def assert_hash_in_epsilon exp, act
    assert_equal exp.keys.sort, act.keys.sort

    exp.keys.each do |k|
      assert_in_epsilon exp[k], act[k], 0.001, "key = #{k.inspect}"
    end
  end

  def assert_parse sexp, ruby
    parser = Flog::NotRubyParser.new scopes: %i[a b c d]

    act = parser.process ruby, "file.rb"
    assert_equal sexp, act
    act
  end

  def assert_process sexp, score = -1, hash = {}
    setup
    @flog.process sexp

    @klass ||= "main"
    @meth  ||= "#none"

    unless score != -1 && hash.empty? then
      key = "#{@klass}#{@meth}"
      act = @flog.calls

      # cheat?
      hash = { key => hash } if hash.keys.all? { |x| Symbol === x }

      assert_equal hash, act # also cheat: needs recursive assert_hash_in_epsilon
    end

    @flog.calculate_total_scores

    assert_in_epsilon score, @flog.total_score
  end

  def test_threshold
    test_flog
    assert_in_epsilon 0.6 * 1.6, @flog.threshold
  end

  def test_no_threshold
    @flog.option[:all] = true
    assert_nil @flog.threshold
  end

  def test_threshold_custom
    @flog.threshold = 0.33

    test_flog
    assert_in_epsilon 0.33 * 1.6, @flog.threshold
  end

  def test_calculate
    setup_my_klass

    @flog.calculate_total_scores
    @flog.calculate

    assert_equal({ 'MyKlass::Base' => 42.0 }, @flog.scores)
    assert_equal({ 'MyKlass::Base' => [["MyKlass::Base#mymethod", 42.0]] }, @flog.method_scores)
  end

  def test_reset
    user_class = %(
        class User
          def blah n
            puts "blah" * n
          end
        end
      )
    user_file = "user.rb"

    @flog.flog_ruby user_class, user_file
    @flog.calculate_total_scores
    @flog.calculate

    assert_equal({ 'User#blah' => 'user.rb:3-5' }, @flog.method_locations)
    assert_equal({ "User#blah" => 2.2 }, @flog.totals)
    assert_in_epsilon(2.2, @flog.total_score)
    assert_in_epsilon(1.0, @flog.multiplier)
    assert_equal({ "User#blah" => { :* => 1.2, :puts => 1.0 } }, @flog.calls)
    assert_equal({ "User" => 2.2 }, @flog.scores)

    @flog.reset

    coder_class = %(
        class Coder
          def happy?
            [true, false].sample
          end
        end
      )
    coder_file = "coder.rb"

    @flog.flog_ruby coder_class, coder_file
    @flog.calculate_total_scores
    @flog.calculate

    assert_equal({ 'Coder#happy?' => 'coder.rb:3-5' }, @flog.method_locations)
    assert_equal({ "Coder#happy?" => 1.0 }, @flog.totals)
    assert_in_epsilon(1.0, @flog.total_score)
    assert_in_epsilon(1.0, @flog.multiplier)
    assert_equal({ "Coder#happy?" => { :sample => 1.0 } }, @flog.calls)
    assert_equal({ "Coder" => 1.0 }, @flog.scores)
  end

  def test_method_scores
    user_class = %(
      module User
        class Account
          def blah n
            puts "blah" * n
          end
        end

        class Profile
          def bleh n
            puts "bleh" * n
          end
        end
      end
    )
    user_file = "user.rb"

    @flog.flog_ruby user_class, user_file
    @flog.calculate_total_scores
    @flog.calculate

    expected = {
      "User::Account"=>[["User::Account#blah", 2.2]],
      "User::Profile"=>[["User::Profile#bleh", 2.2]]
    }
    assert_equal(expected, @flog.method_scores)
  end

  def setup_my_klass
    @flog.class_stack  << "Base" << "MyKlass"
    @flog.method_stack << "mymethod"
    @flog.add_to_score "blah", 42
  end
end

class TestFlogDefaultOptions < Minitest::Test
  def test_flog_with_default_options
    # Regression test for issue #84
    # Flog should work with default options (no explicit parser)
    flog = Flog.new
    flog.flog_ruby "2 + 3", "test.rb"
    flog.calculate_total_scores

    assert_in_epsilon 1.6, flog.total_score
  end
end
