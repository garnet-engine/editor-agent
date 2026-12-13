module Garnet::Editor::Agent
  # Bounded handoff from the ACP reader and tool fibers to Workshop's UI
  # thread. Closing also releases workers waiting on a user decision.
  class Mailbox
    @work = Channel(Proc(Nil)).new(128)
    @closed = Channel(Nil).new

    def post(&job : -> Nil) : Nil
      @work.send(job)
    end

    def call(&job : -> T) : T forall T
      result = Channel(T | Exception).new(1)
      post do
        result.send(job.call)
      rescue ex
        result.send(ex)
      end
      value = wait(result)
      raise value if value.is_a?(Exception)
      value
    end

    def wait(channel : Channel(T)) : T forall T
      select
      when response = channel.receive
        response
      when @closed.receive?
        raise Channel::ClosedError.new
      end
    end

    def poll : Nil
      64.times do
        select
        when job = @work.receive?
          return if !job || @closed.closed?
          job.call
        else
          return
        end
      end
    end

    def close : Nil
      @closed.close
      @work.close
    end
  end
end
