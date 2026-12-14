defmodule Baudrate.Media.ImageLoaders do
  @moduledoc """
  The libvips loaders Baudrate allows: JPEG, PNG, GIF and WebP, nothing else
  (ADR 0092).

  libvips picks a loader by sniffing the bytes, not by a suffix or a declared
  type, and the system libvips carries loaders for SVG, CSV, matrix, TIFF,
  HEIF, raw, UltraHDR and its own `.v` format, several of which libvips itself
  marks untrusted. The magic-byte checks in front of every pipeline admit only
  the four formats above; this is the second layer, so a check that is wrong
  or missing cannot reach any other loader. WebP is allowed because every
  stored image is one we wrote as WebP and read back.

  `install!/0` runs once, first thing at boot, and raises if libvips refuses:
  the node does not start with every loader open.
  """

  @formats [:jpeg, :png, :gif, :webp]

  @doc "The loader formats libvips may use."
  @spec formats() :: [atom()]
  def formats, do: @formats

  @doc """
  Blocks every libvips loader except `formats/0`. Raises when libvips cannot
  apply the block.
  """
  @spec install!() :: :ok
  def install! do
    case Vix.Vips.allow_loaders(@formats) do
      :ok -> :ok
      {:error, reason} -> raise "libvips refused the loader allowlist: #{inspect(reason)}"
    end
  end
end
