using System;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Ryujinx.Common.Callbacks;
using Ryujinx.Common;

namespace Ryujinx.Library
{
    [JsonSerializable(typeof(AlertHelper.TextInputRequest))]
    [JsonSerializable(typeof(AlertHelper.AlertRequest))]
    [JsonSerializable(typeof(AlertHelper.UserSelectRequest))]
    internal partial class AlertJsonContext : JsonSerializerContext
    {
    }
    
    public static class AlertHelper
    {
        /// <returns>false when no app handler took the request (the callback will never fire).</returns>
        public static bool ShowAlertWithTextInput(
            string title,
            string message,
            string placeholder,
            Action<string?>? onTextEntered)
        {
            var callbackId = Guid.NewGuid().ToString("N");
            var resultCallback = $"show_text_input_result_{callbackId}";

            CallbackRegistry.RegisterManagedCallback(resultCallback, data =>
            {
                CallbackRegistry.UnregisterManagedCallback(resultCallback);

                string? result = data.Length > 0 ? Encoding.UTF8.GetString(data) : null;
                onTextEntered?.Invoke(result);
            });

            var request = new TextInputRequest
            {
                Title = title,
                Message = message,
                Placeholder = placeholder,
                CallbackId = callbackId
            };

            byte[] bytes = JsonSerializer.SerializeToUtf8Bytes(
                request,
                AlertJsonContext.Default.TextInputRequest
            );

            if (!CallbackRegistry.Invoke("show_text_input", bytes))
            {
                CallbackRegistry.UnregisterManagedCallback(resultCallback);
                return false;
            }

            return true;
        }

        /// Player select (Animal Crossing party play, save-data account pick): the app
        /// shows the profile list and sends back the chosen user id, "" when cancelled.
        /// <returns>false when no app handler took the request (the callback will never fire).</returns>
        public static bool ShowUserSelect(string title, UserSelectEntry[] users, Action<string?>? onPicked)
        {
            var callbackId = Guid.NewGuid().ToString("N");
            var resultCallback = $"show_user_select_result_{callbackId}";

            CallbackRegistry.RegisterManagedCallback(resultCallback, data =>
            {
                CallbackRegistry.UnregisterManagedCallback(resultCallback);

                string? result = data.Length > 0 ? Encoding.UTF8.GetString(data) : null;
                onPicked?.Invoke(result);
            });

            var request = new UserSelectRequest
            {
                Title = title,
                CallbackId = callbackId,
                Users = users
            };

            byte[] bytes = JsonSerializer.SerializeToUtf8Bytes(
                request,
                AlertJsonContext.Default.UserSelectRequest
            );

            if (!CallbackRegistry.Invoke("show_user_select", bytes))
            {
                CallbackRegistry.UnregisterManagedCallback(resultCallback);
                return false;
            }

            return true;
        }

        public static void ShowAlert(string title, string message, bool cancel)
        {
            var request = new AlertRequest
            {
                Title = title,
                Message = message,
                Cancel = cancel
            };

            byte[] bytes = JsonSerializer.SerializeToUtf8Bytes(
                request,
                AlertJsonContext.Default.AlertRequest
            );

            CallbackRegistry.Invoke("show_alert", bytes);
        }
        
        internal sealed class TextInputRequest
        {
            public string Title { get; set; } = "";
            public string Message { get; set; } = "";
            public string Placeholder { get; set; } = "";
            public string CallbackId { get; set; } = "";
        }

        public sealed class UserSelectEntry
        {
            public string UserId { get; set; } = "";
            public string Name { get; set; } = "";
            public bool IsOpened { get; set; }
        }

        internal sealed class UserSelectRequest
        {
            public string Title { get; set; } = "";
            public string CallbackId { get; set; } = "";
            public UserSelectEntry[] Users { get; set; } = [];
        }

        internal sealed class AlertRequest
        {
            public string Title { get; set; } = "";
            public string Message { get; set; } = "";
            public bool Cancel { get; set; }
        }
    }
}